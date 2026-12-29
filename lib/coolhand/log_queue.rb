# frozen_string_literal: true

module Coolhand
  # Runs log-shipping work on background threads so a slow or unreachable Coolhand backend can't
  # add latency to the host app's own LLM calls.
  #
  # Work is spread over two lanes, each with its own bounded queue and worker thread: `:default`
  # for the one-log-per-intercepted-call sends, and `:batch` for whole-batch jobs (download +
  # one send per item) that can run for minutes. Keeping them apart stops a long batch from
  # delaying — or, once the queue fills, evicting — the real-time logs.
  #
  # Each queue is bounded by job count and by the bytes its jobs hold (oldest job dropped when either
  # is exceeded), restarts itself in a forked child, and
  # is flushed at process exit. Work runs inline instead when `config.async_logging` is false,
  # when `config.debug_mode` is on (debug output should appear in order), or when the caller is
  # already a worker thread (a queued job's own sends don't re-enter a queue).
  #
  # A job submitted with a `client_unique_id` is also tracked, so {LogQueue.await_delivery} can wait
  # for that one log (not the whole queue) and learn whether its send actually succeeded.
  module LogQueue
    MAX_QUEUE_SIZE = 1000
    # Each queued log can hold request and response bodies up to `max_captured_body_bytes` (1 MB by
    # default), so a count alone would let a long outage queue gigabytes. Per lane; see `bytes:` on
    # {LogQueue.submit}.
    MAX_QUEUED_BYTES = 64 * 1024 * 1024
    DEFAULT_FLUSH_TIMEOUT = 5

    # Delivery state of one queued job: pending until the job returns (delivered when it returned a
    # non-nil result, failed when it returned nil, raised, or was dropped before it ran).
    class Delivery
      def initialize
        @mutex = Mutex.new
        @done = ConditionVariable.new
        @state = nil
      end

      def finish(delivered)
        @mutex.synchronize do
          @state ||= delivered ? :delivered : :failed
          @done.broadcast
        end
      end

      # The final state (:delivered or :failed), or nil if the deadline passed first.
      def wait(deadline)
        @mutex.synchronize do
          loop do
            return @state if @state
            return nil unless LogQueue.wait_for(@done, @mutex, deadline)
          end
        end
      end
    end

    # Wraps a job so its outcome lands on a Delivery and its registry entry is always cleared.
    class TrackedJob
      def initialize(job, delivery, on_settle)
        @job = job
        @delivery = delivery
        @on_settle = on_settle
      end

      def call
        delivered = false
        begin
          result = @job.call
          delivered = !result.nil?
          result
        ensure
          settle(delivered)
        end
      end

      # The job was discarded before it could run (queue full, reset).
      def abandon
        settle(false)
      end

      private

      def settle(delivered)
        @delivery.finish(delivered)
        @on_settle.call(delivered)
      end
    end

    # A job whose submitter must learn that it was discarded before it ran (queue full, reset).
    class AbandonableJob
      def initialize(job, on_abandon)
        @job = job
        @on_abandon = on_abandon
      end

      def call
        @job.call
      end

      def abandon
        @on_abandon.call
      end
    end

    # The pending deliveries, keyed by client_unique_id (several logs may share an id), plus the
    # most recent ids whose last send failed, so feedback arriving after the fact still sees it.
    class Deliveries
      MAX_FAILED_IDS = 1000

      def initialize
        @mutex = Mutex.new
        @by_id = Hash.new { |hash, id| hash[id] = [] }
        @failed = {}
        @pid = Process.pid
      end

      def track(client_unique_id, job)
        delivery = Delivery.new
        @mutex.synchronize do
          drop_inherited_entries
          @by_id[client_unique_id] << delivery
        end
        TrackedJob.new(job, delivery, ->(delivered) { settle(client_unique_id, delivery, delivered) })
      end

      # [pending deliveries, whether the id's last finished send failed]
      def snapshot(client_unique_id)
        @mutex.synchronize do
          drop_inherited_entries
          [@by_id.key?(client_unique_id) ? @by_id[client_unique_id].dup : [], @failed.key?(client_unique_id)]
        end
      end

      def clear
        @mutex.synchronize do
          @by_id.clear
          @failed.clear
        end
      end

      private

      def settle(client_unique_id, delivery, delivered)
        @mutex.synchronize do
          remember_outcome(client_unique_id, delivered)
          next unless @by_id.key?(client_unique_id)

          @by_id[client_unique_id].delete(delivery)
          @by_id.delete(client_unique_id) if @by_id[client_unique_id].empty?
        end
      end

      def remember_outcome(client_unique_id, delivered)
        @failed.delete(client_unique_id)
        return if delivered

        @failed[client_unique_id] = true
        @failed.shift while @failed.size > MAX_FAILED_IDS
      end

      # A forked child inherits the parent's entries but not the worker that would settle them.
      def drop_inherited_entries
        return if @pid == Process.pid

        @pid = Process.pid
        @by_id.clear
        @failed.clear
      end
    end

    # A queued job and the bytes it was declared to hold.
    Entry = Struct.new(:job, :bytes)
    private_constant :Entry

    # One bounded FIFO plus the thread that drains it.
    class Lane
      attr_reader :thread

      def initialize
        @mutex = Mutex.new
        @wakeup = ConditionVariable.new
        @idle = ConditionVariable.new
        @jobs = []
        @queued_bytes = 0
        @thread = nil
        @pid = Process.pid
        @busy = false
      end

      def enqueue(job, bytes = 0)
        @mutex.synchronize do
          restart_after_fork
          drop_oldest while full_for?(bytes)
          @jobs << Entry.new(job, bytes)
          @queued_bytes += bytes
          ensure_worker
          @wakeup.signal
        end
      end

      # True once every queued job has finished, false if the timeout elapsed first.
      def flush(deadline)
        @mutex.synchronize do
          # A forked child's copy of the queue belongs to the parent's worker; nothing to wait on.
          return true if @pid != Process.pid
          # A dead worker will never drain the queue, so don't wait on it.
          return @jobs.empty? unless @thread&.alive?

          wait_until_drained(deadline)
        end
      end

      def reset!
        thread = nil
        @mutex.synchronize do
          thread = @thread
          abandon(@jobs)
          @jobs.clear
          @queued_bytes = 0
          @thread = nil
          @busy = false
          @wakeup.broadcast
          @idle.broadcast
        end
        thread&.join(1)
        thread&.kill if thread&.alive?
      end

      private

      # The caller holds the mutex.
      def wait_until_drained(deadline)
        loop do
          return true unless @jobs.any? || @busy
          return false unless LogQueue.wait_for(@idle, @mutex, deadline)
        end
      end

      def abandon(entries)
        entries.each { |entry| entry.job.abandon if entry.job.respond_to?(:abandon) }
      end

      # The caller holds the mutex. A job too big for the byte budget on its own is still queued, once
      # everything older has gone: its bytes are bounded by the capture limit, not by this budget.
      def full_for?(bytes)
        return false if @jobs.empty?

        @jobs.size >= MAX_QUEUE_SIZE || @queued_bytes + bytes > MAX_QUEUED_BYTES
      end

      def drop_oldest
        entry = @jobs.shift
        @queued_bytes -= entry.bytes
        abandon([entry])
        LogQueue.record_failure
        Coolhand.log "⚠️ Log queue full (#{MAX_QUEUE_SIZE} logs or #{MAX_QUEUED_BYTES} bytes); " \
                     "dropping the oldest pending log"
      end

      # A forked child inherits the queue's memory but not its worker thread.
      def restart_after_fork
        return if @pid == Process.pid

        @pid = Process.pid
        @jobs = []
        @queued_bytes = 0
        @thread = nil
        @busy = false
      end

      def ensure_worker
        return if @thread&.alive?

        @thread = Thread.new { work }
        @thread.report_on_exception = false
      end

      def work
        loop do
          job = next_job
          break unless job

          begin
            run(job)
          ensure
            @mutex.synchronize do
              @busy = false
              @idle.broadcast
            end
          end
        end
      end

      def next_job
        @mutex.synchronize do
          @wakeup.wait(@mutex) while @jobs.empty? && @thread == Thread.current
          return nil unless @thread == Thread.current

          @busy = true
          entry = @jobs.shift
          @queued_bytes -= entry.bytes
          entry.job
        end
      end

      def run(job)
        job.call
      rescue StandardError => e
        LogQueue.record_failure
        Coolhand.log "❌ Error in background log job: #{e.message}"
      end
    end

    LANES = { default: Lane.new, batch: Lane.new }.freeze
    DELIVERIES = Deliveries.new

    @at_exit_mutex = Mutex.new
    @at_exit_registered = false
    @failure_mutex = Mutex.new
    @failures = 0
    @failures_pid = Process.pid
    @before_flush = []

    class << self
      # Queues the job on a background lane, or runs it inline (see the module comment). With a
      # `client_unique_id`, the job's outcome is tracked for {await_delivery}: it counts as delivered
      # when the block returns a non-nil value, and as failed when it returns nil or raises. `on_abandon`
      # is called if the queued job is discarded before it runs. `requeue: true` lets a job running on a
      # worker queue its continuation at the back of the lane, behind the jobs submitted meanwhile, instead
      # of running it inline. `bytes` is the size of the data the job holds (a caller that knows it passes
      # it): the oldest queued jobs are dropped while the queue's total would pass MAX_QUEUED_BYTES.
      def submit(lane: :default, client_unique_id: nil, on_abandon: nil, requeue: false, bytes: 0, &job)
        return yield unless async? || (requeue && worker_thread?)

        register_at_exit
        job = DELIVERIES.track(client_unique_id, job) if client_unique_id
        job = AbandonableJob.new(job, on_abandon) if on_abandon
        enqueue_or_abandon(LANES.fetch(lane), job, bytes)
        nil
      end

      # Waits for the queued log(s) carrying this client_unique_id, ignoring everything else in the
      # queue. Returns :delivered or :failed once its send has completed (:failed also covers a send
      # that failed earlier and hasn't been retried), :timeout if it is still sending, or :none when
      # this process has no record of it (sent inline, or never queued here).
      def await_delivery(client_unique_id, timeout: DEFAULT_FLUSH_TIMEOUT)
        deliveries, failed_earlier = DELIVERIES.snapshot(client_unique_id)
        return (failed_earlier ? :failed : :none) if deliveries.empty?

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        states = deliveries.map { |delivery| delivery.wait(deadline) }
        return :timeout if states.include?(nil)

        states.include?(:delivered) ? :delivered : :failed
      end

      # Blocks until every queued job has finished or the timeout elapses. Returns true when
      # every lane drained in time and no log send failed (after retries) since the last drained
      # flush; false means a timeout or a lost log. A job that finished is not a job that delivered.
      def flush(timeout = DEFAULT_FLUSH_TIMEOUT)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        @before_flush.each(&:call)
        drained = LANES.values.map { |lane| lane.flush(deadline) }.all?
        drained && take_failures.zero?
      end

      # Runs the hook at the start of every flush, the exit flush included, so work buffered outside the
      # lanes can be queued before the wait. The hook must not raise.
      def before_flush(&hook)
        @before_flush << hook
      end

      # Called by a worker's send that gave up, so `flush` can report it.
      def record_failure
        @failure_mutex.synchronize do
          forget_inherited_failures
          @failures += 1
        end
      end

      # Whether {submit} would queue a job now, rather than run it inline. A caller whose `bytes:` is costly
      # to work out can skip it when this is false.
      def async?
        Coolhand.configuration.async_logging && !Coolhand.configuration.debug_mode && !worker_thread?
      end

      # True on a queue worker, whose sends are retried and tracked rather than run in the host's path.
      def worker_thread?
        LANES.each_value.any? { |lane| lane.thread == Thread.current }
      end

      # One condition-variable wait bounded by a monotonic deadline (the caller holds the mutex and
      # re-checks its condition). False once the deadline has passed.
      def wait_for(condition, mutex, deadline)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return false unless remaining.positive?

        condition.wait(mutex, remaining)
        true
      end

      # Registers the exit flush, once per process. Also called by buffers outside the lanes, whose
      # events an inline drain can leave for a later flush.
      def register_at_exit
        @at_exit_mutex.synchronize do
          return if @at_exit_registered

          @at_exit_registered = true
          at_exit { flush }
        end
      end

      # Testing-only: discard queued work and stop the workers.
      def reset!
        LANES.each_value(&:reset!)
        DELIVERIES.clear
        take_failures
      end

      private

      # A tracked job that never reaches the queue must still settle, or waiters would hang on it.
      def enqueue_or_abandon(lane, job, bytes)
        lane.enqueue(job, bytes)
      rescue StandardError
        job.abandon if job.respond_to?(:abandon)
        raise
      end

      def take_failures
        @failure_mutex.synchronize do
          forget_inherited_failures
          @failures.tap { @failures = 0 }
        end
      end

      # A forked child inherits the parent's count, but those sends were the parent's.
      def forget_inherited_failures
        return if @failures_pid == Process.pid

        @failures_pid = Process.pid
        @failures = 0
      end
    end
  end
end
