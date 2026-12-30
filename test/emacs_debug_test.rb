# frozen_string_literal: true

require "test_helper"
require "open3"
require "tempfile"

class EmacsDebugTest < Minitest::Test
  def setup
    @orig_app_root = EmacsDebug.app_root
    @orig_container_root = EmacsDebug.container_root
    @orig_host_root = EmacsDebug.host_root
    @captured_lisp = []
  end

  def teardown
    EmacsDebug.app_root = @orig_app_root
    EmacsDebug.container_root = @orig_container_root
    EmacsDebug.host_root = @orig_host_root
  end

  def with_mocked_emacs(eval_lisp: nil)
    orig_available = EmacsDebug.method(:available?)
    orig_eval_lisp = EmacsDebug.send(:method, :eval_lisp)
    captured = @captured_lisp
    handler = eval_lisp || ->(lisp) { captured << lisp }

    EmacsDebug.singleton_class.define_method(:available?) { true }
    EmacsDebug.singleton_class.send(:define_method, :eval_lisp) { |lisp| handler.call(lisp) }
    EmacsDebug.private_class_method :eval_lisp

    yield
  ensure
    EmacsDebug.singleton_class.define_method(:available?, orig_available)
    EmacsDebug.singleton_class.send(:define_method, :eval_lisp, orig_eval_lisp)
    EmacsDebug.private_class_method :eval_lisp
  end

  def test_debug_generates_elisp_with_emacs_hooks_and_fallbacks
    with_mocked_emacs do
      thread = EmacsDebug.debug("hello \"world\"\nline 2")
      thread.join
    end

    assert_equal 1, @captured_lisp.size
    lisp = @captured_lisp.first

    assert_includes lisp, "(if (and (boundp 'emacs-debug-open-file-function) emacs-debug-open-file-function)"
    assert_includes lisp, "(remove-overlays (point-min) (point-max) 'emacs-debug t)"
    assert_includes lisp, "emacs-debug-highlight-face"
    assert_includes lisp, "'(:background \"#ffff00\")"
    assert_includes lisp, "(overlay-put ov 'emacs-debug t)"
    assert_includes lisp, "(if (and (boundp 'emacs-debug-display-buffer-function) emacs-debug-display-buffer-function)"
    assert_includes lisp, "emacs-debug-buffer-mode"
    assert_includes lisp, "hello \\\"world\\\"\\nline 2"
  end

  def test_debug_formats_non_string_objects_with_pretty_inspect
    obj = { key: "value", numbers: [1, 2, 3] }
    with_mocked_emacs do
      thread = EmacsDebug.debug(obj)
      thread.join
    end

    assert_equal 1, @captured_lisp.size
    lisp = @captured_lisp.first

    assert_includes lisp, "value"
    assert_includes lisp, "[1, 2, 3]"
    assert_includes lisp, EmacsDebug::Lisp.escape(obj.pretty_inspect)
  end

  def test_debug_in_isolated_process_without_prior_require_pp
    code = <<~RUBY
      require "emacs_debug"
      EmacsDebug.singleton_class.define_method(:available?) { true }
      captured = nil
      EmacsDebug.singleton_class.send(:define_method, :eval_lisp) { |lisp| captured = lisp }
      t = EmacsDebug.debug({ key: "val" })
      t.join
      puts "OK" if captured && captured.include?("val")
    RUBY

    lib_path = File.expand_path("../lib", __dir__)
    out, err, status = Open3.capture3("ruby", "-I#{lib_path}", "-e", code)
    assert status.success?, "Subprocess failed: #{err}"
    assert_equal "OK\n", out
  end

  def test_open_error_translates_container_path_and_escapes_file
    EmacsDebug.app_root = "/app/"
    EmacsDebug.container_root = "/app/"
    EmacsDebug.host_root = "/Users/me/my \"project\"/"

    fake_loc = Struct.new(:absolute_path, :lineno).new("/app/models/user.rb", 42)
    fake_err = StandardError.new("invalid \"input\"")
    fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

    with_mocked_emacs do
      EmacsDebug.open_error(fake_err)
    end

    assert_equal 1, @captured_lisp.size
    lisp = @captured_lisp.first

    assert_includes lisp, '/Users/me/my \"project\"/models/user.rb'
    assert_includes lisp, "(forward-line (1- 42))"
    assert_includes lisp, '"*Error*"'
    assert_includes lisp, 'invalid \"input\"'
  end

  def test_open_error_matches_app_root_on_directory_boundary_without_trailing_slash
    EmacsDebug.app_root = "/app"
    EmacsDebug.container_root = "/app"
    EmacsDebug.host_root = "/Users/me/myapp"

    loc_class = Struct.new(:absolute_path, :lineno)
    fake_err = StandardError.new("boom")
    fake_err.define_singleton_method(:backtrace_locations) do
      [
        loc_class.new(nil, 1),
        loc_class.new("/app2/models/other.rb", 10),
        loc_class.new("/app/models/user.rb", 42)
      ]
    end

    with_mocked_emacs do
      EmacsDebug.open_error(fake_err)
    end

    assert_equal 1, @captured_lisp.size
    lisp = @captured_lisp.first

    assert_includes lisp, "/Users/me/myapp/models/user.rb"
    assert_includes lisp, "(forward-line (1- 42))"
    refute_includes lisp, "/app2/models/other.rb"
  end

  def test_open_error_ignores_sibling_directory_when_app_root_lacks_trailing_slash
    EmacsDebug.app_root = "/app"

    fake_loc = Struct.new(:absolute_path, :lineno).new("/app2/models/user.rb", 10)
    fake_err = StandardError.new("boom")
    fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

    with_mocked_emacs do
      EmacsDebug.open_error(fake_err)
    end

    assert_empty @captured_lisp
  end

  def test_open_error_rescues_unexpected_standard_error_from_eval_lisp_and_warns
    EmacsDebug.app_root = "/app"

    fake_loc = Struct.new(:absolute_path, :lineno).new("/app/models/user.rb", 42)
    fake_err = StandardError.new("boom")
    fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

    result = :not_nil
    _out, err = capture_io do
      with_mocked_emacs(eval_lisp: ->(_lisp) { raise "unexpected failure" }) do
        result = EmacsDebug.open_error(fake_err)
      end
    end

    assert_nil result
    assert_equal "emacs_debug: RuntimeError: unexpected failure\n", err
  end

  def test_open_error_rescues_unexpected_standard_error_before_eval_lisp_and_warns
    EmacsDebug.app_root = "/app"

    fake_loc = Struct.new(:absolute_path, :lineno).new("/app/models/user.rb", nil)
    fake_err = StandardError.new("boom")
    fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

    result = :not_nil
    _out, err = capture_io do
      with_mocked_emacs do
        result = EmacsDebug.open_error(fake_err)
      end
    end

    assert_nil result
    assert_match(/\Aemacs_debug: TypeError: /, err)
    assert_empty @captured_lisp
  end

  def test_open_error_does_not_swallow_non_standard_error_exceptions
    EmacsDebug.app_root = "/app"

    fake_loc = Struct.new(:absolute_path, :lineno).new("/app/models/user.rb", 42)
    fake_err = StandardError.new("boom")
    fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

    with_mocked_emacs(eval_lisp: ->(_lisp) { raise Interrupt, "interrupted" }) do
      assert_raises(Interrupt) do
        EmacsDebug.open_error(fake_err)
      end
    end
  end

  def test_debug_rescues_unexpected_standard_error_and_warns
    _out, err = capture_io do
      with_mocked_emacs(eval_lisp: ->(_lisp) { raise "async failure" }) do
        thread = EmacsDebug.debug("hello")
        thread.join
      end
    end

    assert_equal "emacs_debug: RuntimeError: async failure\n", err
  end

  def test_elisp_evaluates_in_emacs_batch_default_and_customized
    skip "emacs binary not available" unless system("which emacs > /dev/null 2>&1")

    Tempfile.create(["emacs_debug_sample", ".rb"]) do |tmp|
      tmp.write("line 1\nline 2\nline 3\nline 4\n")
      tmp.flush

      open_expr = EmacsDebug::Lisp.open_and_highlight(tmp.path, 3)
      disp_expr = EmacsDebug::Lisp.display_in_buffer("*Debug*", tmp.path, 3, "debug payload")
      combined = "(progn #{open_expr} #{disp_expr})"

      # 1. Default behavior (zero-config fallback) + overlay cleanup on repeat
      open_expr_line2 = EmacsDebug::Lisp.open_and_highlight(tmp.path, 2)
      script_default = <<~ELISP
        (progn
          (defun recenter (&optional arg) nil)
          #{combined}
          #{open_expr_line2}
          (with-current-buffer (get-file-buffer "#{tmp.path}")
            (let ((ovs (overlays-in (point-min) (point-max))))
              (unless (= (length ovs) 1)
                (error "Expected exactly 1 overlay after second call, got %d" (length ovs)))
              (let ((ov (car ovs)))
                (unless (equal (overlay-get ov 'face) '(:background "#ffff00"))
                  (error "Unexpected default face: %S" (overlay-get ov 'face)))
                (unless (eq (overlay-get ov 'emacs-debug) t)
                  (error "Missing emacs-debug overlay property"))
                (unless (= (line-number-at-pos (overlay-start ov)) 2)
                  (error "Expected overlay on line 2, got %d" (line-number-at-pos (overlay-start ov)))))))
          (with-current-buffer "*Debug*"
            (unless (eq major-mode 'special-mode)
              (error "Expected special-mode, got %S" major-mode))
            (unless (string-match-p "debug payload" (buffer-string))
              (error "Missing payload in *Debug* buffer")))
          (princ "DEFAULT_OK"))
      ELISP

      out, err, status = Open3.capture3("emacs", "--batch", "--eval", script_default)
      assert status.success?, "Emacs default eval failed: #{err}"
      assert_includes out, "DEFAULT_OK"

      # 2. Custom face & custom buffer mode
      script_custom_vars = <<~ELISP
        (progn
          (defun recenter (&optional arg) nil)
          (setq emacs-debug-highlight-face 'highlight)
          (setq emacs-debug-buffer-mode #'text-mode)
          #{combined}
          (with-current-buffer (get-file-buffer "#{tmp.path}")
            (let ((ov (car (overlays-in (point-min) (point-max)))))
              (unless (eq (overlay-get ov 'face) 'highlight)
                (error "Expected highlight face, got %S" (overlay-get ov 'face)))))
          (with-current-buffer "*Debug*"
            (unless (eq major-mode 'text-mode)
              (error "Expected text-mode, got %S" major-mode)))
          (princ "CUSTOM_VARS_OK"))
      ELISP

      out, err, status = Open3.capture3("emacs", "--batch", "--eval", script_custom_vars)
      assert status.success?, "Emacs custom vars eval failed: #{err}"
      assert_includes out, "CUSTOM_VARS_OK"

      # 3. Custom open-file and display-buffer functions
      script_custom_funcs = <<~ELISP
        (progn
          (setq my-opened nil)
          (setq my-displayed nil)
          (setq emacs-debug-open-file-function
                (lambda (file line) (setq my-opened (list file line))))
          (setq emacs-debug-display-buffer-function
                (lambda (name file line text) (setq my-displayed (list name file line text))))
          #{combined}
          (unless (equal my-opened (list "#{tmp.path}" 3))
            (error "Unexpected my-opened: %S" my-opened))
          (unless (equal my-displayed (list "*Debug*" "#{tmp.path}" 3 "debug payload"))
            (error "Unexpected my-displayed: %S" my-displayed))
          (princ "CUSTOM_FUNCS_OK"))
      ELISP

      out, err, status = Open3.capture3("emacs", "--batch", "--eval", script_custom_funcs)
      assert status.success?, "Emacs custom funcs eval failed: #{err}"
      assert_includes out, "CUSTOM_FUNCS_OK"
    end
  end
end

class ConfigurationTest < Minitest::Test
  def setup
    @config = EmacsDebug::Configuration.new
    @config.container_root = "/app/"
    @config.host_root = "/Users/me/myapp/"
  end

  def test_config_accessors_delegate_to_configuration
    orig = EmacsDebug.host_root
    EmacsDebug.host_root = "/Users/me/other/"
    assert_equal "/Users/me/other/", EmacsDebug.configuration.host_root
  ensure
    EmacsDebug.host_root = orig
  end

  def test_resolve_path_translates_container_path_to_host_path
    assert_equal "/Users/me/myapp/models/user.rb", @config.resolve_path("/app/models/user.rb")
  end

  def test_resolve_path_is_identity_without_host_root
    @config.host_root = nil
    ENV.delete("EMACS_DEBUG_HOST_ROOT")
    assert_equal "/app/models/user.rb", @config.resolve_path("/app/models/user.rb")
  end

  def test_resolve_path_is_identity_for_paths_outside_container_root
    assert_equal "/gems/foo.rb", @config.resolve_path("/gems/foo.rb")
  end

  def test_resolve_path_without_trailing_slashes_on_roots
    @config.container_root = "/app"
    @config.host_root = "/Users/me/myapp"

    assert_equal "/Users/me/myapp/models/user.rb", @config.resolve_path("/app/models/user.rb")
    assert_equal "/Users/me/myapp", @config.resolve_path("/app")
    assert_equal "/Users/me/myapp/", @config.resolve_path("/app/")
  end

  def test_resolve_path_with_mixed_trailing_slashes
    @config.container_root = "/app"
    @config.host_root = "/Users/me/myapp/"
    assert_equal "/Users/me/myapp/models/user.rb", @config.resolve_path("/app/models/user.rb")

    @config.container_root = "/app/"
    @config.host_root = "/Users/me/myapp"
    assert_equal "/Users/me/myapp/models/user.rb", @config.resolve_path("/app/models/user.rb")
  end

  def test_resolve_path_does_not_match_sibling_directory_without_trailing_slash
    @config.container_root = "/app"
    @config.host_root = "/Users/me/myapp"

    assert_equal "/app2/foo.rb", @config.resolve_path("/app2/foo.rb")
  end

  def test_resolve_path_handles_root_directory_and_empty_or_nil_inputs
    @config.container_root = "/"
    @config.host_root = "/host"
    assert_equal "/host/etc/hosts", @config.resolve_path("/etc/hosts")

    @config.container_root = ""
    assert_equal "/app/foo.rb", @config.resolve_path("/app/foo.rb")

    @config.container_root = "/app"
    assert_nil @config.resolve_path(nil)
  end

  def test_app_path_matches_on_directory_boundary
    @config.app_root = "/app"
    assert @config.app_path?("/app/models/user.rb")
    assert @config.app_path?("/app")
    refute @config.app_path?("/app2/models/user.rb")
    refute @config.app_path?(nil)

    @config.app_root = "/app/"
    assert @config.app_path?("/app/models/user.rb")
    refute @config.app_path?("/app2/models/user.rb")

    @config.app_root = ""
    refute @config.app_path?("/app/models/user.rb")

    @config.app_root = nil
    refute @config.app_path?("/app/models/user.rb")
  end
end
