require "test_helper"
require "open3"
require "tmpdir"

class EmacsServerFileForDockerTest < Minitest::Test
  SCRIPT = File.expand_path("../bin/emacs-server-file-for-docker", __dir__)

  def setup
    @dir = Dir.mktmpdir
    @source = File.join(@dir, "server")
    @dest = File.join(@dir, "docker")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def run_script(host, env: {})
    Open3.capture3(env, "bash", SCRIPT, host, @source, @dest)
  end

  def write_source(content)
    File.write(@source, content)
  end

  # Puts a fake `docker` on PATH that prints the given getent output.
  def fake_docker(getent_output)
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    path = File.join(bin, "docker")
    File.write(path, "#!/bin/sh\ncat <<'EOF'\n#{getent_output}EOF\n")
    File.chmod(0o755, path)
    { "PATH" => "#{bin}:#{ENV.fetch('PATH')}" }
  end

  def test_rewrites_address_and_keeps_port_pid_and_auth
    write_source("127.0.0.1:4567 1234\nAUTHKEY\n")
    _out, err, status = run_script("172.17.0.1")

    assert status.success?, err
    assert_equal "172.17.0.1:4567 1234\nAUTHKEY\n", File.read(@dest)
    assert_equal 0o600, File.stat(@dest).mode & 0o777
  end

  def test_uses_first_ipv4_when_getent_returns_several_addresses
    write_source("127.0.0.1:4567 1234\nAUTHKEY\n")
    env = fake_docker("fd00::1 host.docker.internal\n192.168.65.254 host.docker.internal\n" \
                      "192.168.65.253 host.docker.internal\n")
    _out, err, status = run_script("host.docker.internal", env: env)

    assert status.success?, err
    assert_equal "192.168.65.254:4567 1234\nAUTHKEY\n", File.read(@dest)
  end

  def test_fails_when_getent_returns_no_ipv4
    write_source("127.0.0.1:4567 1234\nAUTHKEY\n")
    env = fake_docker("fd00::1 host.docker.internal\n")
    _out, err, status = run_script("host.docker.internal", env: env)

    refute status.success?
    assert_match(/failed to resolve/, err)
    refute File.exist?(@dest)
  end

  def test_keeps_existing_dest_when_port_is_missing
    write_source("\nAUTHKEY\n")
    File.write(@dest, "previous\n")
    _out, err, status = run_script("172.17.0.1")

    refute status.success?
    assert_match(/no numeric port/, err)
    assert_equal "previous\n", File.read(@dest)
  end

  def test_keeps_existing_dest_when_port_is_not_numeric
    write_source("127.0.0.1:abc 1234\nAUTHKEY\n")
    File.write(@dest, "previous\n")
    _out, _err, status = run_script("172.17.0.1")

    refute status.success?
    assert_equal "previous\n", File.read(@dest)
  end

  def test_keeps_existing_dest_when_auth_is_missing
    write_source("127.0.0.1:4567 1234\n")
    File.write(@dest, "previous\n")
    _out, err, status = run_script("172.17.0.1")

    refute status.success?
    assert_match(/no auth key/, err)
    assert_equal "previous\n", File.read(@dest)
  end
end
