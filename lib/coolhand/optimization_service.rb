# frozen_string_literal: true

require_relative "api_service"
require_relative "pagination"
require_relative "read_query"

module Coolhand
  # Rows stay plain Symbol-keyed Hashes so a field the server adds later is not dropped in transit.
  OptimizationListResult = Struct.new(:optimizations, :pagination, keyword_init: true)

  # Reads the optimizations Coolhand proposes for the client's workloads and how each one ended.
  # Read-only; there are no write endpoints here. Requires the client's **private** key. See
  # docs/optimizations.md.
  class OptimizationService < ApiService
    include ReadQuery

    ERROR_NOUN = "Optimization"
    BLANK_ID_MESSAGE = "id must be a non-empty optimization hashid"

    def initialize
      super("v2/optimizations")
    end

    # Filters, field reference and error semantics: docs/optimizations.md.
    def list_optimizations(status: nil, optimization_type: nil, category: nil, template_id: nil, workload_id: nil,
      optimization_id: nil, search: nil, days_back: nil, sort_by: nil, page: nil, per: nil)
      query = {
        status: status,
        optimization_type: optimization_type,
        category: category,
        template_id: template_id,
        workload_id: workload_id,
        optimization_id: optimization_id,
        search: search,
        days_back: days_back,
        sort_by: sort_by,
        page: page,
        per: per
      }.compact

      fetch_list(query, OptimizationListResult, :optimizations, page: page, per: per)
    end

    # By hashid. The list fields plus `agent_instructions` while the optimization is `proposed`.
    def get_optimization(id)
      get_json(resource_url(id, "get_optimization: #{BLANK_ID_MESSAGE}"), ERROR_NOUN)
    end
  end
end
