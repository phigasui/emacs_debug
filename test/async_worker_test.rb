# frozen_string_literal: true

require "test_helper"

class AsyncWorkerTest < Minitest::Test
  def teardown
    @worker&.shutdown
  end

  def test_rejects_invalid_max_queue_size
    [0, -1, 1.5, "10", nil].each do |invalid|
      assert_raises(ArgumentError) do
        EmacsDebug::AsyncWorker.new(max_queue_size: invalid)
      end
    end
  end

  def test_executes_jobs_serially_in_fifo_order_on_single_thread
    @worker = EmacsDebug::AsyncWorker.new
    seen = []
    thread_ids = []
    mu = Mutex.new

    jobs = (1..5).map do |i|
      @worker.enqueue do
        mu.synchronize do
          seen << i
          thread_ids << Thread.current.object_id
        end
      end
    end

    jobs.each { |j| assert_same j, j.join(5) }
    assert_equal [1, 2, 3, 4, 5], seen
    assert_equal 1, thread_ids.uniq.size
  end

  def test_job_join_respects_timeout_limit
    @worker = EmacsDebug::AsyncWorker.new
    started = Queue.new
    release = Queue.new

    job = @worker.enqueue do
      started << true
      release.pop
    end

    started.pop
    assert_nil job.join(0)
    assert_nil job.join(-1)
    assert_nil job.join(Float::NAN)
    assert_nil job.join(0.02)

    release << true
    assert_same job, job.join(Float::INFINITY)
    assert_predicate job, :finished?
    assert_same job, job.join(0)
    assert_same job, job.join(Float::NAN)
  ensure
    release&.close
  end

  def test_rescues_standard_error_and_processes_next_job
    errors = []
    @worker = EmacsDebug::AsyncWorker.new(on_error: ->(e) { errors << e })

    j1 = @worker.enqueue { raise "boom" }
    ran_second = false
    j2 = @worker.enqueue { ran_second = true }

    assert_same j1, j1.join(5)
    assert_same j2, j2.join(5)
    assert_equal 1, errors.size
    assert_equal "boom", errors.first.message
    assert ran_second
  end

  def test_survives_when_on_error_handler_raises
    @worker = EmacsDebug::AsyncWorker.new(on_error: ->(_e) { raise IOError, "closed stream" })

    j1 = @worker.enqueue { raise "boom" }
    ran_second = false
    j2 = @worker.enqueue { ran_second = true }

    assert_same j1, j1.join(5)
    assert_same j2, j2.join(5)
    assert ran_second
  end

  def test_finishes_queued_jobs_when_worker_exits_abnormally
    @worker = EmacsDebug::AsyncWorker.new
    started = Queue.new
    release = Queue.new

    j1 = @worker.enqueue do
      Thread.current.report_on_exception = false
      started << true
      release.pop
      raise ScriptError, "fatal worker error"
    end
    started.pop
    j2 = @worker.enqueue { :never_runs }

    release << true
    assert_same j1, j1.join(5)
    assert_same j2, j2.join(5)
    assert_predicate j2, :finished?

    # A subsequent enqueue starts a fresh worker thread cleanly.
    recovered = false
    j3 = @worker.enqueue { recovered = true }
    assert_same j3, j3.join(5)
    assert recovered
  ensure
    release&.close
  end

  def test_drops_newest_non_blocking_when_queue_full_and_warns_once_per_burst
    drops = []
    @worker = EmacsDebug::AsyncWorker.new(max_queue_size: 2, on_drop: ->(max) { drops << max })

    started = Queue.new
    release = Queue.new
    started2 = Queue.new
    release2 = Queue.new
    executed = []

    running = @worker.enqueue do
      started << true
      release.pop
      executed << :running
    end
    started.pop

    queued1 = @worker.enqueue { executed << :q1 }
    queued2 = @worker.enqueue { executed << :q2 }
    dropped1 = @worker.enqueue { executed << :dropped1 }
    dropped2 = @worker.enqueue { executed << :dropped2 }

    # Dropped jobs return immediately finished without blocking the caller.
    assert_predicate dropped1, :finished?
    assert_predicate dropped2, :finished?
    assert_same dropped1, dropped1.join(0)
    assert_equal [2], drops

    release << true
    [running, queued1, queued2].each { |j| assert_same j, j.join(5) }
    assert_equal %i[running q1 q2], executed

    # Shut down to ensure the worker observed an empty queue and reset the
    # warning latch, then verify a second overflow episode warns again.
    @worker.shutdown

    r2 = @worker.enqueue do
      started2 << true
      release2.pop
    end
    started2.pop

    q3 = @worker.enqueue { nil }
    q4 = @worker.enqueue { nil }
    d3 = @worker.enqueue { nil }

    assert_predicate d3, :finished?
    assert_equal [2, 2], drops

    release2 << true
    [r2, q3, q4].each { |j| assert_same j, j.join(5) }
  ensure
    release&.close
    release2&.close
  end

  def test_recovers_after_fork_in_child_process
    skip "Process.fork not supported on this platform" unless Process.respond_to?(:fork)

    @worker = EmacsDebug::AsyncWorker.new
    parent_ran = false
    @worker.enqueue { parent_ran = true }.join(5)
    assert parent_ran

    reader, writer = IO.pipe
    pid = Process.fork do
      reader.close
      child_result = nil
      job = @worker.enqueue { child_result = "child-#{Process.pid}" }
      job.join(5)
      writer.write(child_result.to_s)
      writer.close
      exit!(0)
    end
    writer.close

    output = reader.read
    reader.close
    _, status = Process.wait2(pid)

    assert_predicate status, :success?
    assert_equal "child-#{pid}", output
  end
end
