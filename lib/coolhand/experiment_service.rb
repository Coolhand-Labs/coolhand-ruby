# frozen_string_literal: true

require_relative "api_service"
require_relative "pagination"
require_relative "read_query"
require_relative "write_requests"
require_relative "experiment_event_service"
require_relative "experiment_status_cache"

module Coolhand
  # Rows stay plain Symbol-keyed Hashes so a field the server adds later is not dropped in transit.
  ExperimentListResult = Struct.new(:experiments, :pagination, keyword_init: true)

  # Coolhand's experiments (A/B tests). Squishling detects `Coolhand.experiment_service` and calls
  # {#register}, {#expose}, {#ended} and {#experiment_status}, which work with the ingest key and never
  # raise. {#list_experiments}, {#get_experiment}, {#get_experiment_by_key}, {#register_experiment} and
  # {#update_experiment} need the client's **private** key and raise like the other read services. See
  # docs/experiments.md.
  class ExperimentService < ApiService
    include ReadQuery
    include WriteRequests

    ERROR_NOUN = "Experiment"
    BLANK_ID_MESSAGE = "id must be a non-empty experiment hashid"
    # Callers wait on the status read before assigning a challenger, so a hung API must cost them
    # seconds, not the 60-second read timeout; on nil they fall back to the champion.
    STATUS_TIMEOUT = 5
    STATUSES = %w[running concluded cancelled].freeze
    REVISION_TIMES = %i[registered_at ended_at].freeze

    def initialize
      super("v2/experiments")
    end

    # Filters, pagination and errors: docs/experiments.md.
    def list_experiments(status: nil, origin: nil, kind: nil, workload_id: nil, q: nil, page: nil, per: nil)
      query = { status: status, origin: origin, kind: kind, workload_id: workload_id, q: q,
                page: page, per: per }.compact
      fetch_list(query, ExperimentListResult, :experiments, page: page, per: per)
    end

    # By hashid. Adds `result` (the last evaluation), `revisions` and each arm's `live` traffic to the list
    # fields.
    def get_experiment(id)
      get_json(resource_url(id, "get_experiment: #{BLANK_ID_MESSAGE}"), ERROR_NOUN)
    end

    # By the key it was registered with; the same body as {#get_experiment}. A key with an empty, `.` or
    # `..` segment can't be put in the path and raises {Coolhand::Error} before any request.
    def get_experiment_by_key(key)
      get_json(by_key_url("get_experiment_by_key", key), ERROR_NOUN)
    end

    # Registers an A/B test for Coolhand to score. `arms` is an Array of Hashes (`key`, `role`, and
    # optionally `name`, `template_id`, `template_external_key`). Times may be Time, DateTime, Date or
    # ISO 8601 Strings. `traffic_mode: "shadow"` registers a shadow test instead (arms `baseline` and
    # `apprentice`, an optional `comparator`), for which the server makes `evaluate_at` optional; a split
    # test without one is refused with a 422. Returns the experiment (detail view).
    def register_experiment(key:, name:, arms:, evaluate_at: nil, hypothesis: nil, kind: nil, primary_metric: nil,
      started_at: nil, workload_id: nil, traffic_mode: nil, comparator: nil)
      experiment = {
        key: key, name: name, hypothesis: hypothesis, kind: kind, primary_metric: primary_metric,
        started_at: time_param(:started_at, started_at), evaluate_at: time_param(:evaluate_at, evaluate_at),
        workload_id: workload_id, traffic_mode: traffic_mode, comparator: comparator, arms: arms
      }.compact
      request_json(:post, api_endpoint, ERROR_NOUN, body: { experiment: experiment })
    end

    # Sends only the fields given. `status:` ends a running test (`"concluded"` or `"cancelled"`); an
    # ended one can't be reopened (422). Returns the experiment (detail view).
    def update_experiment(id, name: nil, hypothesis: nil, primary_metric: nil, evaluate_at: nil, status: nil)
      url = resource_url(id, "update_experiment: #{BLANK_ID_MESSAGE}")
      experiment = { name: name, hypothesis: hypothesis, primary_metric: primary_metric,
                     evaluate_at: time_param(:evaluate_at, evaluate_at), status: status }.compact
      request_json(:patch, url, ERROR_NOUN, body: { experiment: experiment })
    end

    # Queues Squishling's `experiment.registered` payload and returns nil. Never raises. See
    # docs/experiments.md for when it is sent.
    def register(payload)
      ExperimentEventService.enqueue(ExperimentEventService::REGISTERED, payload)
    end

    # Queues Squishling's `experiment.exposure` payload and returns nil. Never raises. See
    # docs/experiments.md for when it is sent.
    def expose(payload)
      ExperimentEventService.enqueue(ExperimentEventService::EXPOSURE, payload)
    end

    # Queues Squishling's `experiment.ended` payload and returns nil. Never raises. See
    # docs/experiments.md for when it is sent.
    def ended(payload)
      ExperimentEventService.enqueue(ExperimentEventService::ENDED, payload)
    end

    # Whether the experiment, and each fingerprint, should still run: `{ key:, status:, started_at:,
    # evaluate_at:, ended_at:, revisions: [{ fingerprint:, status:, traffic_percent:, registered_at:,
    # ended_at: }] }`, or nil for an unknown key, any error or a timeout. Never raises. Works with the
    # ingest key (which reads only experiments Squishling reported) or the private key. Cached per key.
    def experiment_status(experiment_key)
      cache_key = [base_url, api_key, experiment_key]
      # The first caller's read takes at most a connect, a TLS handshake (Net::HTTP applies
      # open_timeout to both) and a read, with no automatic retry (see ReadRequests#build_http), so
      # the callers waiting on it give up a second after it would have.
      ExperimentStatusCache.fetch(cache_key, wait: (STATUS_TIMEOUT * 3) + 1) { fetch_status(experiment_key) }
    rescue StandardError
      nil
    end

    private

    def fetch_status(experiment_key)
      body = get_json(by_key_url("experiment_status", experiment_key), ERROR_NOUN, timeout: STATUS_TIMEOUT)
      status = status_info(body)
      log "⚠️ experiment_status(#{experiment_key.inspect}): unexpected response shape" unless status
      status
    rescue HttpError => e
      # A 404 is the normal answer for an experiment the server doesn't know (yet).
      log "⚠️ experiment_status(#{experiment_key.inspect}) failed: #{e.message}" unless e.status == 404
      nil
    rescue StandardError => e
      log "⚠️ experiment_status(#{experiment_key.inspect}) failed: #{e.message}"
      nil
    end

    # Projects the ingest key's status body, or the private key's detail body, onto the status fields,
    # so callers see one shape whichever key the gem holds. Nil if it is neither.
    def status_info(raw)
      return nil unless raw.is_a?(Hash) && raw[:key].is_a?(String) && STATUSES.include?(raw[:status])
      return nil unless raw[:started_at].is_a?(String) && raw[:evaluate_at].is_a?(String)

      revisions = Array(raw[:revisions]).map { |entry| revision_info(entry) }
      return nil if revisions.include?(nil)

      { key: raw[:key], status: raw[:status], started_at: raw[:started_at], evaluate_at: raw[:evaluate_at],
        ended_at: optional_string(raw[:ended_at]), revisions: revisions.freeze }.freeze
    end

    def revision_info(raw)
      return nil unless raw.is_a?(Hash) && raw[:fingerprint].is_a?(String) && STATUSES.include?(raw[:status])

      traffic = raw[:traffic_percent]
      { fingerprint: raw[:fingerprint], status: raw[:status], traffic_percent: traffic.is_a?(Numeric) ? traffic : nil,
        **REVISION_TIMES.to_h { |field| [field, optional_string(raw[field])] } }.freeze
    end

    def optional_string(value)
      value.is_a?(String) ? value : nil
    end
  end
end
