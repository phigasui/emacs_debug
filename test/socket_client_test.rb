require "test_helper"
require "minitest/mock"
require "socket"
require "tmpdir"

class SocketClientTest < Minitest::Test
  Client = EmacsDebug::SocketClient
  Error = EmacsDebug::EmacsServerProtocol::Error

  def setup
    @saved_env = ENV.to_hash.slice(
      "EMACS_SOCKET_NAME", "XDG_RUNTIME_DIR", "TMPDIR"
    )
  end

  def teardown
    %w[EMACS_SOCKET_NAME XDG_RUNTIME_DIR TMPDIR].each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
  end

  def test_socket_path_uses_absolute_name_when_it_contains_slash
    ENV["EMACS_SOCKET_NAME"] = "/custom/place/mysocket"
    assert_equal "/custom/place/mysocket", Client.socket_path
  end

  def test_socket_path_expands_bare_name_under_socket_dir
    ENV.delete("EMACS_SOCKET_NAME")
    ENV.delete("XDG_RUNTIME_DIR")
    ENV["TMPDIR"] = "/some/tmp"
    assert_equal "/some/tmp/emacs#{Process.uid}/server", Client.socket_path
  end

  def test_socket_path_prefers_xdg_runtime_dir
    ENV.delete("EMACS_SOCKET_NAME")
    ENV["XDG_RUNTIME_DIR"] = "/run/user/1000"
    assert_equal "/run/user/1000/emacs/server", Client.socket_path
  end

  def test_socket_path_honours_bare_socket_name
    ENV["EMACS_SOCKET_NAME"] = "myname"
    ENV["XDG_RUNTIME_DIR"] = "/run/user/1000"
    assert_equal "/run/user/1000/emacs/myname", Client.socket_path
  end

  def test_socket_path_falls_back_when_emacs_socket_name_is_empty
    ENV["EMACS_SOCKET_NAME"] = ""
    ENV["XDG_RUNTIME_DIR"] = "/run/user/1000"
    assert_equal "/run/user/1000/emacs/server", Client.socket_path
  end

  def test_socket_path_falls_back_to_tmp_when_tmpdir_is_empty
    ENV["EMACS_SOCKET_NAME"] = ""
    ENV["XDG_RUNTIME_DIR"] = ""
    ENV["TMPDIR"] = ""
    assert_equal "/tmp/emacs#{Process.uid}/server", Client.socket_path
  end

  def test_available_is_false_without_a_socket
    ENV["EMACS_SOCKET_NAME"] = "/nonexistent/path/socket"
    refute Client.available?
  end

  def test_eval_raises_client_error_without_a_socket
    ENV["EMACS_SOCKET_NAME"] = "/nonexistent/path/socket"

    error = assert_raises(Error) { Client.eval("(+ 1 2)") }

    assert_match(%r{no Emacs socket at /nonexistent/path/socket}, error.message)
  end

  def test_eval_wraps_connection_refused_in_client_error
    # A short base dir keeps the path well under the Unix-socket length limit.
    Dir.mktmpdir("esc", "/tmp") do |dir|
      path = File.join(dir, "server")
      UNIXServer.new(path).close # leaves a stale socket file nobody listens on
      ENV["EMACS_SOCKET_NAME"] = path

      error = assert_raises(Error) { Client.eval("(+ 1 2)") }

      assert_match(/couldn't reach Emacs socket at #{Regexp.escape(path)}/, error.message)
    end
  end

  def test_eval_wraps_io_error_raised_while_reading
    ENV["EMACS_SOCKET_NAME"] = "/fake/emacs/server"
    fake_socket = Object.new
    fake_socket.define_singleton_method(:write) { |*| true }
    fake_socket.define_singleton_method(:wait_readable) { |*| true }
    fake_socket.define_singleton_method(:readpartial) { |*| raise IOError, "closed stream" }
    fake_socket.define_singleton_method(:close) { nil }

    error = File.stub(:socket?, true) do
      UNIXSocket.stub(:new, fake_socket) do
        assert_raises(Error) { Client.eval("(+ 1 2)") }
      end
    end

    assert_match(%r{couldn't reach Emacs socket at /fake/emacs/server}, error.message)
    assert_includes error.message, "closed stream"
  end

  def test_eval_wraps_io_error_raised_while_writing
    ENV["EMACS_SOCKET_NAME"] = "/fake/emacs/server"
    closed = false
    fake_socket = Object.new
    fake_socket.define_singleton_method(:write) { |*| raise IOError, "closed stream" }
    fake_socket.define_singleton_method(:close) { closed = true }

    error = File.stub(:socket?, true) do
      UNIXSocket.stub(:new, fake_socket) do
        assert_raises(Error) { Client.eval("(+ 1 2)") }
      end
    end

    assert_includes error.message, "closed stream"
    assert closed, "socket should be closed after a failed write"
  end

  def test_eval_wraps_too_long_socket_path_in_client_error
    path = "/tmp/#{'x' * 200}/server"
    ENV["EMACS_SOCKET_NAME"] = path

    error = File.stub(:socket?, true) do
      assert_raises(Error) { Client.eval("(+ 1 2)") }
    end

    assert_match(/couldn't reach Emacs socket at/, error.message)
    assert_includes error.message, "too long unix socket path"
  end
end
