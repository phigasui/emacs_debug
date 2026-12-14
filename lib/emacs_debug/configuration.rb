module EmacsDebug
  # Holds the handful of roots that tell emacs_debug which frames belong to
  # the app and how to translate a path from this process's filesystem to
  # the one Emacs sees. Kept apart from the public API so emacs_debug.rb is
  # just `debug` / `open_error` / dispatch.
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
  end
end
