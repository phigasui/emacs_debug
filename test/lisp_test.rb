require "test_helper"

class LispTest < Minitest::Test
  Lisp = EmacsDebug::Lisp

  def test_escape_handles_backslash_quote_and_newline
    assert_equal 'a\\\\b\\"c\\nd', Lisp.escape(%(a\\b"c\nd))
  end

  # Debug text and exception messages may hold invalid bytes or come in
  # another encoding; escaping must not raise and must yield valid UTF-8.
  def test_escape_scrubs_invalid_utf8
    result = Lisp.escape(%(bad\xFF"byte))
    assert_equal Encoding::UTF_8, result.encoding
    assert_predicate result, :valid_encoding?
    assert_equal %(bad�\\"byte), result
  end

  def test_escape_reinterprets_binary_as_utf8
    binary = %(日本"\n).b
    result = Lisp.escape(binary)
    assert_equal Encoding::UTF_8, result.encoding
    assert_equal %(日本\\"\\n), result
  end

  def test_escape_scrubs_invalid_binary_bytes
    result = Lisp.escape("ok\xFF\xFE".b)
    assert_predicate result, :valid_encoding?
    assert_equal "ok��", result
  end

  def test_escape_reinterprets_us_ascii_high_bytes_as_utf8
    result = Lisp.escape("a日".b.force_encoding(Encoding::US_ASCII))
    assert_equal "a日", result
  end

  def test_escape_transcodes_other_encodings
    sjis = %(日本").encode(Encoding::Shift_JIS)
    result = Lisp.escape(sjis)
    assert_equal Encoding::UTF_8, result.encoding
    assert_equal %(日本\\"), result
  end

  def test_escape_replaces_invalid_bytes_in_other_encodings
    result = Lisp.escape((+"a\xFFb").force_encoding(Encoding::EUC_JP))
    assert_predicate result, :valid_encoding?
    assert_equal "a�b", result
  end

  def test_escape_falls_back_for_dummy_encodings
    result = Lisp.escape((+"abc").force_encoding(Encoding::UTF_7))
    assert_equal "abc", result
    assert_equal Encoding::UTF_8, result.encoding
  end

  def test_display_in_buffer_accepts_mixed_encodings
    lisp = Lisp.display_in_buffer("*Debug*", "/tmp/日.rb".b, 1, "\xFF bad".b)
    assert_predicate lisp, :valid_encoding?
    assert_includes lisp, "/tmp/日.rb:1"
    assert_includes lisp, %((insert "� bad"))
  end

  def test_string_wraps_in_quotes_and_escapes
    assert_equal %("a\\"b"), Lisp.string(%(a"b))
  end

  # Regression tests for the escaping bug: file paths and buffer names used
  # to be embedded raw, so a `"` or `\` in a path corrupted the Lisp.
  def test_open_and_highlight_escapes_quotes_in_path
    lisp = Lisp.open_and_highlight('/tmp/we"ird/user.rb', 42)
    assert_includes lisp, '(find-file "/tmp/we\\"ird/user.rb")'
  end

  def test_open_and_highlight_escapes_backslashes_in_path
    lisp = Lisp.open_and_highlight('C:\\app\\user.rb', 42)
    assert_includes lisp, '(find-file "C:\\\\app\\\\user.rb")'
  end

  def test_open_and_highlight_coerces_line_to_integer
    lisp = Lisp.open_and_highlight("/tmp/user.rb", "42")
    assert_includes lisp, "(forward-line (1- 42))"
  end

  def test_open_and_highlight_rejects_non_integer_line
    assert_raises(ArgumentError) { Lisp.open_and_highlight("/tmp/user.rb", "not-a-line") }
  end

  def test_display_in_buffer_escapes_all_embedded_values
    lisp = Lisp.display_in_buffer('*Deb"ug*', '/tmp/we"ird.rb', 7, %(text with "quote"))
    assert_includes lisp, '(get-buffer-create "*Deb\\"ug*")'
    # The header carries the (escaped) file path.
    assert_includes lisp, 'we\\"ird.rb:7'
    assert_includes lisp, 'text with \\"quote\\"'
  end
end
