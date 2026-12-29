# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require_relative "api_service"
require_relative "log_queue"

module Coolhand
  # Delivers the experiment service's events to `POST /api/v2/experiment_events`, with whatever key the
  # gem is configured with (the ingest key is enough). Reached through {ExperimentService#register},
  # {ExperimentService#expose} and {ExperimentService#ended}; see docs/experiments.md.
  #
  # Events are serialized on the caller's thread into a process-wide buffer, and one {LogQueue} job at a
  # time drains it, a batch per job, so they are sent off the caller's thread and covered by
  # `Coolhand.flush` and the exit flush. The buffer is separate from the LogQueue's because one job carries
  # a whole batch.
  class ExperimentEventService < ApiService
    MAX_EVENTS_PER_BATCH = 500
    # The endpoint rejects registrations and endings past this many in one request.
    MAX_REGISTRATIONS_AND_ENDINGS_PER_BATCH = 50
    MAX_QUEUED_EVENTS = 10_000
    # Each queued event can be MAX_EVENT_BYTES, so the count alone would allow over 1GB.
    MAX_QUEUED_BYTES = 32 * 1024 * 1024
    # The server rejects any single event larger than this.
    MAX_EVENT_BYTES = 128 * 1024
    # The server refuses an ingest-key body over 10MB with a 413; stay a little under it.
    MAX_BATCH_BYTES = (10 * 1024 * 1024) - 1024
    BATCH_ENVELOPE_BYTES = '{"events":[]}'.bytesize
    RETRY_DELAY = 1
    # Log delivery's retryable errors, widened by the ambiguous ones (a read timeout, a reset connection)
    # it won't retry: the server dedupes exposures and endings and upserts registrations, so a resent
    # batch is safe.
    NETWORK_ERRORS = [
      *PostDelivery::RETRYABLE_ERRORS, Net::ReadTimeout, Net::WriteTimeout, Errno::ECONNRESET, Errno::EPIPE,
      Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH, EOFError, OpenSSL::SSL::SSLError
    ].freeze
    REGISTERED = "experiment.registered"
    EXPOSURE = "experiment.exposure"
    ENDED = "experiment.ended"

    # `label` names the event in a rejection warning, since the server reports only its index.
    Event = Struct.new(:json, :bytes, :capped, :label)

    # One request's events, in queue order. Registrations and endings past the per-request cap are held
    # for the next request rather than sent to be rejected.
    class Batch
      attr_reader :events, :held

      def initialize
        @events = []
        @held = []
        @bytes = BATCH_ENVELOPE_BYTES
        @capped = 0
      end

      # Takes the event into the batch or the held list; false, taking nothing, once the batch is full.
      def offer(event)
        return false if @events.size >= MAX_EVENTS_PER_BATCH
        return hold(event) if event.capped && @capped >= MAX_REGISTRATIONS_AND_ENDINGS_PER_BATCH
        return false if !@events.empty? && @bytes + event.bytes + 1 > MAX_BATCH_BYTES

        @bytes += event.bytes + (@events.empty? ? 0 : 1)
        @capped += 1 if event.capped
        @events << event
        true
      end

      private

      def hold(event)
        @held << event
        true
      end
    end

    @mutex = Mutex.new
    @queue = []
    @draining = false
    @warned_full = false
    @pid = Process.pid

    class << self
      # Queues the event (a Hash whose `type` must be `type`) and returns nil. Never raises.
      def enqueue(type, payload)
        event = build_event(type, payload)
        submit_drain if event && schedule(event)
        nil
      rescue StandardError => e
        Coolhand.log "⚠️ Dropped an #{type} event: #{e.class}: #{e.message}"
        nil
      end

      # Testing-only: discard queued events.
      def reset!
        @mutex.synchronize { forget_queue }
      end

      private

      def build_event(type, payload)
        actual = payload.is_a?(Hash) ? payload[:type] || payload["type"] : nil
        unless actual == type
          Coolhand.log "⚠️ Dropped an experiment event: expected type #{type.inspect}, got #{actual.inspect}"
          return nil
        end

        # Serialized now, so a later change to the caller's Hash isn't sent and an event that can't be
        # serialized doesn't sink the batch it would have joined.
        json = JSON.generate(payload)
        if json.bytesize > MAX_EVENT_BYTES
          Coolhand.log "⚠️ Dropped an #{type} event: it is larger than the server's 128KB event limit"
          return nil
        end

        Event.new(json, json.bytesize, type != EXPOSURE, label(type, payload))
      end

      def label(type, payload)
        field = type == EXPOSURE ? :call_id : :fingerprint
        key, id = [:experiment_key, field].map { |name| payload.key?(name) ? payload[name] : payload[name.to_s] }
        "#{type} for #{key.to_s.inspect} (#{field} #{id})"
      end

      # True when a drain job must be submitted for the event.
      def schedule(event)
        LogQueue.register_at_exit
        @mutex.synchronize do
          forget_inherited_queue
          # Summed rather than tracked: the queue holds at most MAX_QUEUED_EVENTS, and a running total
          # would have to follow every way an event leaves it.
          if @queue.size >= MAX_QUEUED_EVENTS || @queue.sum(&:bytes) + event.bytes > MAX_QUEUED_BYTES
            warn_full
            next false
          end

          @queue << event
          claim_drain
        end
      end

      # Run before every flush, so events a discarded or failed drain left behind are still sent.
      def resume_drain
        start = @mutex.synchronize do
          forget_inherited_queue
          claim_drain
        end
        submit_drain if start
      end

      # The caller holds the mutex. True when the caller must submit the drain job.
      def claim_drain
        return false if @draining || @queue.empty?

        @draining = true
      end

      def warn_full
        LogQueue.record_failure
        return if @warned_full

        @warned_full = true
        Coolhand.log "⚠️ Experiment event queue is full (#{MAX_QUEUED_EVENTS} events or #{MAX_QUEUED_BYTES} bytes); " \
                     "dropping new events until it drains"
      end

      def submit_drain(requeue: false)
        LogQueue.submit(requeue: requeue, on_abandon: method(:drain_abandoned)) { drain }
      rescue StandardError => e
        drain_abandoned
        Coolhand.log "⚠️ Couldn't schedule sending experiment events: #{e.class}: #{e.message}; they stay queued"
      end

      # On a queue worker, sends one batch and, if events remain, requeues itself behind the log sends
      # submitted meanwhile, so a long drain can't hold up the lane they share. One drain is queued or
      # running at a time; whatever stops one early (an error, a discarded job) leaves the rest for the
      # next event's drain or the next flush.
      def drain
        settled = false
        if LogQueue.worker_thread?
          batch = take_batch
          new.deliver_batch(batch) if batch
        else
          drain_inline
        end
        settled = true
        submit_drain(requeue: true) if batch && events_left?
      ensure
        drain_abandoned unless settled
      end

      # Run on the caller's thread (the queue is off), sends only as many events as were queued when it
      # started, so other threads that keep queuing meanwhile can't hold the caller's thread indefinitely.
      def drain_inline
        budget = @mutex.synchronize { @queue.size }
        while (batch = take_batch(more: budget.positive?))
          new.deliver_batch(batch)
          budget -= batch.size
        end
      end

      def drain_abandoned
        @mutex.synchronize { @draining = false }
      end

      # True while events remain, keeping the drain claimed; otherwise ends it.
      def events_left?
        @mutex.synchronize do
          next true unless @queue.empty?

          @draining = false
        end
      end

      # In queue order, holding back registrations and endings past the per-request cap for the next
      # request. Nil, and the drain over, once the buffer is empty or the caller wants no `more`.
      def take_batch(more: true)
        @mutex.synchronize do
          if !more || @queue.empty?
            @draining = false
            next nil
          end

          batch, held, rest = split_batch
          @queue = held + rest
          @warned_full = false if @queue.empty?
          batch
        end
      end

      def split_batch
        batch = Batch.new
        taken = @queue.index { |event| !batch.offer(event) } || @queue.size
        [batch.events, batch.held, @queue.drop(taken)]
      end

      # A forked child inherits the parent's events but not the worker that drains them.
      def forget_inherited_queue
        forget_queue if @pid != Process.pid
      end

      def forget_queue
        @pid = Process.pid
        @queue = []
        @draining = false
        @warned_full = false
      end
    end

    LogQueue.before_flush { resume_drain }

    def initialize
      super("v2/experiment_events")
    end

    # @api private
    # Sends one batch, retrying a queued send once on a network error, 429 or 5xx, and logs each
    # rejected event. Never raises.
    def deliver_batch(batch)
      body = "{\"events\":[#{batch.map(&:json).join(',')}]}"
      return log_debug_batch(body) if debug_mode?
      return drop(batch, "an API key is required") unless Coolhand.required_field?(api_key)

      result = post_with_retry(body)
    rescue StandardError => e
      drop(batch, e.is_a?(HttpError) ? "#{e.status} - #{format_error_body(e.body)}" : "#{e.class}: #{e.message}")
    else
      log_rejected(result, batch)
    end

    private

    def post_with_retry(body)
      retried = false
      begin
        post_once(*events_request(body))
      rescue StandardError => e
        raise if retried || !LogQueue.worker_thread? || !retryable?(e)

        retried = true
        log "⚠️ Experiment events request failed (#{e.message}); retrying in #{RETRY_DELAY}s"
        sleep(RETRY_DELAY)
        retry
      end
    end

    def retryable?(error)
      return error.status == 429 || error.status >= 500 if error.is_a?(HttpError)

      NETWORK_ERRORS.any? { |klass| error.is_a?(klass) }
    end

    def events_request(body)
      uri = URI.parse(api_endpoint)
      request = Net::HTTP::Post.new(uri.request_uri)
      apply_headers(request, create_request_options(nil))
      request.body = body
      [uri, request]
    end

    def drop(batch, reason)
      LogQueue.record_failure if LogQueue.worker_thread?
      log "❌ Dropped #{batch.size} experiment event(s): #{strip_control_characters(reason)}"
    end

    def log_debug_batch(body)
      log "🛠️ Debug Mode - Experiment events prepared but not sent to API:"
      log body
    end

    def log_rejected(result, batch)
      rejected(result).each do |entry|
        log "⚠️ #{sanitize_warning(event_name(entry[:index], batch))} was rejected: " \
            "#{sanitize_warning(JSON.generate(entry[:errors]))}"
      end
    end

    def rejected(result)
      results = result.is_a?(Hash) ? result[:results] : nil
      Array(results).select { |entry| entry.is_a?(Hash) && entry[:status] == "rejected" }
    end

    def event_name(index, batch)
      event = batch[index] if index.is_a?(Integer) && index >= 0
      event ? event.label : "experiment event #{index}"
    end
  end
end
