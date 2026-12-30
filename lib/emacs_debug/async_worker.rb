module EmacsDebug
  # Serializes asynchronous `EmacsDebug.debug` calls onto a single background
  # worker thread with a bounded FIFO queue. This avoids spawning an unbounded
  # number of threads when `debug` is called in a tight loop, preserves
  # delivery order in Emacs, and never blocks the caller thread.
  #
  # Each `enqueue` returns a lightweight Job handle implementing `#join`,
  # keeping callers that wait on `EmacsDebug.debug(...).join` working without
  # exposing or joining the long-lived worker thread itself.
  class AsyncWorker
    DEFAULT_MAX_QUEUE_SIZE = 100

    class Job
      def initialize(work = nil, finished: false)
        @work = work
        @mutex = Mutex.new
        @cv = ConditionVariable.new
        @finished = finished
      end

      def run(on_error)
        @work&.call
      rescue StandardError => e
        begin
          on_error.call(e)
        rescue StandardError
          nil
        end
      ensure
        finish!
      end

      def finish!
        @mutex.synchronize do
          return if @finished

          @finished = true
          @work = nil
          @cv.broadcast
        end
      end

      def finished?
        @mutex.synchronize { @finished }
      end

      # Waits until this job has finished executing (or been dropped),
      # matching Thread#join(limit) semantics: returns self when finished,
      # or nil if limit elapses before completion.
      def join(limit = nil)
        @mutex.synchronize do
          return self if @finished

          if limit.nil? || limit == Float::INFINITY
            @cv.wait(@mutex) until @finished
          else
            return nil unless limit.positive?

            deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
            until @finished
              remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
              return nil if remaining <= 0

              @cv.wait(@mutex, remaining)
            end
          end

          self
        end
      end
    end

    def initialize(max_queue_size: DEFAULT_MAX_QUEUE_SIZE, on_error: nil, on_drop: nil)
      unless max_queue_size.is_a?(Integer) && max_queue_size.positive?
        raise ArgumentError, "max_queue_size must be a positive integer, got #{max_queue_size.inspect}"
      end

      @max_queue_size = max_queue_size
      @on_error = on_error || ->(e) { warn "emacs_debug: #{e.class}: #{e.message}" }
      @on_drop = on_drop || ->(max) { warn "emacs_debug: debug queue full (max #{max}), dropping debug message" }
      @mutex = Mutex.new
      @cv = ConditionVariable.new
      @queue = []
      @thread = nil
      @stopping = false
      @pid = Process.pid
      @overflow_warned = false
    end

    def enqueue(&block)
      drop = false
      warn_overflow = false
      job = nil

      @mutex.synchronize do
        reset_after_fork! if @pid != Process.pid

        if @queue.size >= @max_queue_size
          drop = true
          unless @overflow_warned
            @overflow_warned = true
            warn_overflow = true
          end
        else
          job = Job.new(block)
          @queue << job
          ensure_worker_started!
          @cv.signal
        end
      end

      if drop
        @on_drop.call(@max_queue_size) if warn_overflow
        return Job.new(finished: true)
      end

      job
    end

    def shutdown
      thread = nil
      @mutex.synchronize do
        reset_after_fork! if @pid != Process.pid
        return unless @thread

        @stopping = true
        thread = @thread
        @cv.broadcast
      end

      thread.join unless thread == Thread.current
    end

    private

    def ensure_worker_started!
      return if @thread&.alive?

      @stopping = false
      @thread = Thread.new { worker_loop }
      @thread.name = "emacs_debug-worker"
    end

    def reset_after_fork!
      @pid = Process.pid
      @queue = []
      @cv = ConditionVariable.new
      @thread = nil
      @stopping = false
      @overflow_warned = false
    end

    def worker_loop
      loop do
        job = @mutex.synchronize do
          while @queue.empty?
            @overflow_warned = false
            if @stopping
              @thread = nil
              @stopping = false
              return
            end

            @cv.wait(@mutex)
          end
          @queue.shift
        end

        job.run(@on_error)
      end
    ensure
      abandoned = []
      @mutex.synchronize do
        if @thread == Thread.current
          @thread = nil
          @stopping = false
          unless @queue.empty?
            abandoned = @queue.dup
            @queue.clear
          end
        end
      end
      abandoned.each(&:finish!)
    end
  end
end
