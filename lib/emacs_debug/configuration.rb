require_relative "emacs_server_protocol"

module EmacsDebug
  # Holds configuration values such as app/container/host roots and client
  # timeout. Kept apart from the public API so emacs_debug.rb is just
  # `debug` / `open_error` / dispatch.
  class Configuration
    attr_writer :app_root, :container_root, :host_root

    # Backtrace frames under this root are the ones open_error jumps to.
    def app_root
      @app_root || (defined?(Rails) ? "#{Rails.root}/app/" : nil)
    end

    # Root of the checkout as seen from this process, e.g. "/app/" inside a
    # container. Paired with host_root to translate file paths so Emacs,
    # running outside the container, opens the matching file on its own
    # filesystem instead of a path that only exists in the container.
    def container_root
      @container_root || (defined?(Rails) ? "#{Rails.root}/" : nil)
    end

    # Root of the same checkout as seen by the Emacs process, e.g.
    # "/Users/me/myapp/". Typically set via EMACS_DEBUG_HOST_ROOT.
    def host_root
      @host_root || ENV["EMACS_DEBUG_HOST_ROOT"]
    end

    # Maximum time (in seconds) clients wait when connecting to or reading from
    # Emacs. Precedence: explicit `timeout=`, then `ENV["EMACS_DEBUG_TIMEOUT"]`,
    # then `EmacsServerProtocol::DEFAULT_TIMEOUT`.
    def timeout
      return @timeout unless @timeout.nil?

      parse_env_timeout(ENV["EMACS_DEBUG_TIMEOUT"])
    end

    def timeout=(value)
      if value.nil?
        @timeout = nil
        return
      end

      raise ArgumentError, "timeout must be a positive finite number, got #{value.inspect}" unless valid_timeout?(value)

      @timeout = value
    end

    # Returns whether +file+ is +app_root+ itself or lives under it on a
    # directory boundary (so "/app" does not match "/app2/foo.rb").
    def app_path?(file)
      path_within_root?(file, app_root)
    end

    # Rewrites a path from this process's view to the Emacs process's view.
    # A no-op unless both roots are set and the path actually lives under
    # container_root (files outside the checkout, e.g. gems, are left be).
    def resolve_path(file)
      root = container_root
      return file unless host_root && path_within_root?(file, root)

      prefix = root_prefix(root.to_s)
      return host_root.to_s unless file.start_with?(prefix)

      File.join(host_root.to_s, file.delete_prefix(prefix))
    end

    private

    def path_within_root?(file, root)
      return false unless file && root

      root_str = root.to_s
      return false if root_str.empty?

      file == root_str || file.start_with?(root_prefix(root_str))
    end

    def root_prefix(root)
      root.end_with?("/") ? root : "#{root}/"
    end

    def valid_timeout?(value)
      value.is_a?(Numeric) && value.real? && value.finite? && value.positive?
    end

    def parse_env_timeout(raw)
      return EmacsServerProtocol::DEFAULT_TIMEOUT if raw.nil?

      stripped = raw.strip
      return EmacsServerProtocol::DEFAULT_TIMEOUT if stripped.empty?

      parsed = Float(stripped)
      return parsed if parsed.finite? && parsed.positive?

      warn_invalid_env_timeout(raw)
      EmacsServerProtocol::DEFAULT_TIMEOUT
    rescue ArgumentError
      warn_invalid_env_timeout(raw)
      EmacsServerProtocol::DEFAULT_TIMEOUT
    end

    def warn_invalid_env_timeout(raw)
      warn "emacs_debug: invalid EMACS_DEBUG_TIMEOUT=#{raw.inspect}; " \
           "using default #{EmacsServerProtocol::DEFAULT_TIMEOUT}s"
    end
  end
end
