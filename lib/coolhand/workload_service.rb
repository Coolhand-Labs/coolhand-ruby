# frozen_string_literal: true

require_relative "api_service"
require_relative "pagination"
require_relative "read_query"
require_relative "write_requests"

module Coolhand
  # Rows stay plain Symbol-keyed Hashes so a field the server adds later is not dropped in transit.
  WorkloadSearchResult = Struct.new(:workloads, :pagination, keyword_init: true)

  # Lists and fetches workloads, and upserts them by key. Requires the client's **private** key.
  # See docs/workload-search.md and docs/declared_workloads.md.
  class WorkloadService < ApiService
    include ReadQuery
    include WriteRequests

    ERROR_NOUN = "Workload"
    BLANK_ID_MESSAGE = "get_workload: id must be a non-empty workload hashid or slug"

    def initialize
      super("v2/workloads")
    end

    # Filters, windows, error semantics and server behaviour: docs/workload-search.md.
    def search_workloads(search: nil, include_archived: nil, include_system: nil, include_templates: nil,
      include_metrics: nil, days_back: nil, since: nil, until: nil, page: nil, per: nil)
      query = {
        search: search,
        include_archived: include_archived,
        include_system: include_system,
        include_templates: include_templates,
        include_metrics: include_metrics,
        days_back: days_back,
        **window_params(since, binding.local_variable_get(:until)),
        page: page,
        per: per
      }.compact

      fetch_list(query, WorkloadSearchResult, :workloads, page: page, per: per)
    end

    # One workload by hashid or slug (case-insensitive), passed through as the path segment and never
    # resolved client-side. A slug changes when the workload is renamed, so keep the hashid. Returns the
    # fields of a `search_workloads` row (including `:slug` and `:url`, both optional) except the list-only
    # `:metrics` and `:templates`. Unfiltered beyond ownership: archived and system workloads are returned
    # too. Raises {Coolhand::HttpError} (404 for an unknown id or slug, or another client's).
    # Details: docs/workload-search.md.
    def get_workload(id)
      get_json(resource_url(id, BLANK_ID_MESSAGE), ERROR_NOUN)
    end

    # Creates the workload with this `key`, or updates the existing one. The key is immutable; a new
    # `name` renames the display name. Returns the workload Hash (the server answers 201 on create,
    # 200 on update). Raises {Coolhand::HttpError} on a non-2xx response. See docs/declared_workloads.md.
    def upsert(key:, name: nil, description: nil, reporter: nil)
      body = { name: name, description: description, reporter: reporter }.compact
      request_json(:put, by_key_url("upsert", key), ERROR_NOUN, body: body)
    end
  end
end
