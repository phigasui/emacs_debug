require "socket"
require_relative "emacs_server_protocol"

module EmacsDebug
  # Talks directly to a running Emacs server over its Unix-domain socket,
  # implementing the subset of the wire protocol described in Emacs's
  # lisp/server.el (see `server-quote-arg` and `server--process-filter-1`)
  # needed to send a `-eval` request. This removes the need for the
  # `emacsclient` binary when Emacs is running on the same machine.
  #
  # TCP servers (`server-use-tcp`, e.g. the Docker host-Emacs setup) are
  # handled by TcpClient instead.
  module SocketClient
    Error = EmacsServerProtocol::Error

    class << self
      # The path emacsclient itself would resolve to: EMACS_SOCKET_NAME (a
      # bare name under the default socket directory, or a path containing
      # "/"), else the default socket name "server".
      def socket_path
        EmacsServerProtocol.resolve_name(ENV["EMACS_SOCKET_NAME"], socket_dir)
      end

      def available?
        File.socket?(socket_path)
      end

      # Evaluates LISP on the server. Raises Error if there's no server to
      # talk to, the connection is refused or fails (including a socket path
      # too long for a Unix-domain address), it doesn't reply within TIMEOUT
      # seconds, or the server returns an `-error` reply.
      def eval(lisp, timeout: EmacsServerProtocol::DEFAULT_TIMEOUT)
        path = socket_path
        raise Error, "no Emacs socket at #{path}" unless File.socket?(path)

        socket = connect(path)
        socket.write("-eval #{EmacsServerProtocol.quote(lisp)} \n")
        EmacsServerProtocol.read_reply(socket, timeout)
      rescue SystemCallError, IOError => e
        raise Error, "couldn't reach Emacs socket at #{path}: #{e.message}"
      ensure
        socket&.close
      end

      private

      # UNIXSocket.new raises ArgumentError when PATH exceeds the platform's
      # sun_path limit (~104 bytes on macOS, 108 on Linux). Rescue it only
      # here so ArgumentErrors from our own code aren't mistaken for an
      # unreachable server.
      def connect(path)
        UNIXSocket.new(path)
      rescue ArgumentError => e
        raise Error, "couldn't reach Emacs socket at #{path}: #{e.message}"
      end

      def socket_dir
        runtime_dir = ENV["XDG_RUNTIME_DIR"]
        return File.join(runtime_dir, "emacs") unless runtime_dir.to_s.empty?

        tmpdir = ENV["TMPDIR"]
        File.join(tmpdir.to_s.empty? ? "/tmp" : tmpdir, "emacs#{Process.uid}")
      end
    end
  end
end
