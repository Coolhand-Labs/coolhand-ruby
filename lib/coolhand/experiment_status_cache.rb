# frozen_string_literal: true

module Coolhand
  # The process-wide cache behind {ExperimentService#experiment_status}: an answer is kept for 60 seconds
  # (the server's `Cache-Control: max-age=60`), a nil one (404, error, timeout) for 5, and concurrent
  # callers for one key wait on the first caller's request instead of sending their own.
  module ExperimentStatusCache
    SUCCESS_TTL = 60
    # Long enough to spare the API a request per caller, short enough that a blip, or an experiment this
    # process has just registered, isn't reported unknown for a minute.
    FAILURE_TTL = 5

    Entry = Struct.new(:value, :expires_at, :done)

    @mutex = Mutex.new
    @settled = ConditionVariable.new
    @entries = {}
    @pid = Process.pid

    class << self
      # The cached value for `key`, or the block's (which must not raise), cached. A caller waiting on
      # another's request gets nil once `wait` seconds pass.
      def fetch(key, wait:)
        entry, owner = claim(key)
        return entry.value if entry.done
        return await(entry, wait) unless owner

        value = nil
        begin
          value = yield
        ensure
          settle(entry, value)
        end
        value
      end

      # Testing-only: forget every answer.
      def reset!
        @mutex.synchronize { @entries.clear }
      end

      private

      def claim(key)
        @mutex.synchronize do
          forget_inherited_entries
          now = monotonic_now
          entry = @entries[key]
          next [entry, false] if entry && (!entry.done || entry.expires_at > now)

          @entries.delete_if { |_, cached| cached.done && cached.expires_at <= now }
          entry = Entry.new(nil, nil, false)
          @entries[key] = entry
          [entry, true]
        end
      end

      def settle(entry, value)
        @mutex.synchronize do
          entry.value = value
          entry.expires_at = monotonic_now + (value.nil? ? FAILURE_TTL : SUCCESS_TTL)
          entry.done = true
          @settled.broadcast
        end
      end

      def await(entry, wait)
        deadline = monotonic_now + wait
        @mutex.synchronize do
          loop do
            return entry.value if entry.done
            return nil unless LogQueue.wait_for(@settled, @mutex, deadline)
          end
        end
      end

      # A forked child inherits entries whose request is still in flight in the parent.
      def forget_inherited_entries
        return if @pid == Process.pid

        @pid = Process.pid
        @entries.clear
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
