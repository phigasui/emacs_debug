require "test_helper"
require "minitest/mock"
require "socket"
require "tmpdir"

class TcpClientTest < Minitest::Test
  Client = EmacsDebug::TcpClient
  Error = EmacsDebug::EmacsServerProtocol::Error

  def setup
    @saved_env = ENV.to_hash.slice(
      "EMACS_SERVER_FILE", "EMACS_SOCKET_NAME", "XDG_CONFIG_HOME"
    )
    @orig_app_root = EmacsDebug.app_root
  end

  def teardown
    %w[EMACS_SERVER_FILE EMACS_SOCKET_NAME XDG_CONFIG_HOME].each { |k| ENV.delete(k) }
    @saved_env.each { |k, v| ENV[k] = v }
    EmacsDebug.app_root = @orig_app_root
  end

  def test_server_file_path_uses_absolute_name_when_it_contains_slash
    ENV["EMACS_SERVER_FILE"] = "/mnt/server/docker"
    assert_equal "/mnt/server/docker", Client.server_file_path
  end

  def test_server_file_path_falls_back_to_default_when_env_is_empty
    ENV.delete("EMACS_SERVER_FILE")
    default_path = Client.server_file_path

    ENV["EMACS_SERVER_FILE"] = ""
    assert_equal default_path, Client.server_file_path
    assert default_path.end_with?("/server")
  end

  def test_read_server_file_parses_valid_file
    with_server_file("192.168.0.1:12345 6789\n#{'a' * 64}") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      host, port, auth = Client.send(:read_server_file)
      assert_equal "192.168.0.1", host
      assert_equal 12_345, port
      assert_equal "a" * 64, auth
    end
  end

  def test_read_server_file_raises_when_missing
    ENV["EMACS_SERVER_FILE"] = "/no/such/server/file"
    error = assert_raises(Error) { Client.send(:read_server_file) }
    assert_match(/no Emacs server file/, error.message)
  end

  def test_read_server_file_raises_on_missing_auth_line
    with_server_file("192.168.0.1:12345 6789") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      assert_raises(Error) { Client.send(:read_server_file) }
    end
  end

  def test_read_server_file_raises_on_non_integer_port
    with_server_file("192.168.0.1:notaport 6789\n#{'a' * 64}") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      error = assert_raises(Error) { Client.send(:read_server_file) }
      assert_match(/malformed/, error.message)
    end
  end

  def test_read_server_file_raises_on_missing_port
    with_server_file("192.168.0.1\n#{'a' * 64}") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      error = assert_raises(Error) { Client.send(:read_server_file) }
      assert_match(/malformed/, error.message)
    end
  end

  def test_read_server_file_parses_bracketed_ipv6
    with_server_file("[::1]:12345 6789\n#{'a' * 64}") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      host, port, auth = Client.send(:read_server_file)
      assert_equal "::1", host
      assert_equal 12_345, port
      assert_equal "a" * 64, auth
    end
  end

  def test_read_server_file_parses_full_bracketed_ipv6_with_trailing_newline
    with_server_file("[0:0:0:0:0:0:0:1]:12345 6789\n#{'a' * 64}\n") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      host, port, auth = Client.send(:read_server_file)
      assert_equal "0:0:0:0:0:0:0:1", host
      assert_equal 12_345, port
      assert_equal "a" * 64, auth
    end
  end

  def test_read_server_file_parses_unbracketed_ipv6
    with_server_file("::1:12345 6789\n#{'a' * 64}") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      host, port, auth = Client.send(:read_server_file)
      assert_equal "::1", host
      assert_equal 12_345, port
      assert_equal "a" * 64, auth
    end
  end

  def test_read_server_file_raises_on_empty_host
    [":12345 6789\n#{'a' * 64}", "[]:12345 6789\n#{'a' * 64}"].each do |contents|
      with_server_file(contents) do |path|
        ENV["EMACS_SERVER_FILE"] = path
        error = assert_raises(Error) { Client.send(:read_server_file) }
        assert_match(/malformed/, error.message)
      end
    end
  end

  def test_read_server_file_raises_on_unmatched_brackets
    cases = [
      "[::1:12345 6789\n#{'a' * 64}",
      "::1]:12345 6789\n#{'a' * 64}",
      "[::1]x:12345 6789\n#{'a' * 64}"
    ]
    cases.each do |contents|
      with_server_file(contents) do |path|
        ENV["EMACS_SERVER_FILE"] = path
        error = assert_raises(Error) { Client.send(:read_server_file) }
        assert_match(/malformed/, error.message)
      end
    end
  end

  def test_read_server_file_raises_on_empty_auth_key
    cases = [
      "192.168.0.1:12345 6789\n",
      "192.168.0.1:12345 6789\n\n",
      "192.168.0.1:12345 6789\n   \n"
    ]
    cases.each do |contents|
      with_server_file(contents) do |path|
        ENV["EMACS_SERVER_FILE"] = path
        error = assert_raises(Error) { Client.send(:read_server_file) }
        assert_match(/malformed/, error.message)
      end
    end
  end

  def test_read_server_file_raises_on_out_of_range_port
    cases = [
      "192.168.0.1:0 6789\n#{'a' * 64}",
      "192.168.0.1:65536 6789\n#{'a' * 64}",
      "192.168.0.1:-1 6789\n#{'a' * 64}"
    ]
    cases.each do |contents|
      with_server_file(contents) do |path|
        ENV["EMACS_SERVER_FILE"] = path
        error = assert_raises(Error) { Client.send(:read_server_file) }
        assert_match(/malformed/, error.message)
      end
    end
  end

  def test_eval_passes_connect_timeout_to_tcp_socket
    with_server_file("127.0.0.1:12345 6789\nsecret-key") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      client_sock, server_sock = Socket.pair(:UNIX, :STREAM)
      server_sock.write("-print ok\n")

      received_args = nil
      fake_new = lambda do |host, port, connect_timeout:|
        received_args = [host, port, connect_timeout]
        client_sock
      end

      reply = TCPSocket.stub(:new, fake_new) do
        Client.eval("(+ 1 2)", timeout: 2.5)
      end

      assert_equal ["127.0.0.1", 12_345, 2.5], received_args
      assert_equal "-print ok\n", reply
      assert_predicate client_sock, :closed?
    ensure
      server_sock&.close
      client_sock&.close
    end
  end

  def test_eval_wraps_socket_error_in_client_error
    with_server_file("no-such-host.invalid:12345 6789\nsecret-key") do |path|
      ENV["EMACS_SERVER_FILE"] = path
      fake_new = ->(*, **) { raise SocketError, "getaddrinfo: nodename nor servname provided" }

      error = TCPSocket.stub(:new, fake_new) do
        assert_raises(Error) { Client.eval("(+ 1 2)") }
      end

      assert_match(/couldn't reach Emacs TCP server at no-such-host\.invalid:12345/, error.message)
      assert_match(/nodename/, error.message)
    end
  end

  def test_eval_wraps_io_error_and_timeout_error_in_client_error
    with_server_file("192.0.2.1:12345 6789\nsecret-key") do |path|
      ENV["EMACS_SERVER_FILE"] = path

      errors = [Errno::ETIMEDOUT.new("Connect timed out"), IOError.new("closed stream")]
      errors << IO::TimeoutError.new("Connect timed out") if defined?(IO::TimeoutError)
      errors.each do |raised|
        fake_new = ->(*, **) { raise raised }
        error = TCPSocket.stub(:new, fake_new) do
          assert_raises(Error) { Client.eval("(+ 1 2)", timeout: 0.1) }
        end

        assert_match(/couldn't reach Emacs TCP server at 192\.0\.2\.1:12345/, error.message)
        assert_includes error.message, raised.message
      end
    end
  end

  def test_open_error_does_not_leak_socket_error
    with_server_file("no-such-host.invalid:12345 6789\nsecret-key") do |path|
      ENV["EMACS_SOCKET_NAME"] = "/no/such/emacs/socket"
      ENV["EMACS_SERVER_FILE"] = path
      EmacsDebug.app_root = "/app/"

      fake_loc = Struct.new(:absolute_path, :lineno).new("/app/foo.rb", 10)
      fake_err = StandardError.new("boom")
      fake_err.define_singleton_method(:backtrace_locations) { [fake_loc] }

      fake_new = ->(*, **) { raise SocketError, "getaddrinfo: Name or service not known" }

      _out, err_output = capture_io do
        result = TCPSocket.stub(:new, fake_new) do
          EmacsDebug.open_error(fake_err)
        end
        assert_nil result
      end

      assert_match(/no reachable Emacs server/, err_output)
    end
  end

  def test_available_is_false_without_a_server_file
    ENV["EMACS_SERVER_FILE"] = "/no/such/server/file"
    refute Client.available?
  end

  private

  def with_server_file(contents)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "server")
      File.write(path, contents)
      yield path
    end
  end
end
