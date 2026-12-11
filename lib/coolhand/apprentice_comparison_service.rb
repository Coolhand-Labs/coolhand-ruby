# frozen_string_literal: true

require_relative "api_service"
require_relative "pagination"
require_relative "read_query"

module Coolhand
  ApprenticeComparisonWindow = Struct.new(:from, :to, keyword_init: true)

  # The server's paired exact sign test. `verdict` is one of `insufficient_data`, `no_difference`,
  # `apprentice_better` or `champion_better`; it is never computed here.
  ApprenticeComparisonResult = Struct.new(
    :apprentice_right, :champion_right, :legacy_apprentice_right, :decisive, :min_decisive, :p_value, :verdict,
    keyword_init: true
  )

  # `by_champion_answer` and `by_apprentice_confidence` are open-ended objects in the API definition,
  # so they stay plain Symbol-keyed Hashes; every other field is typed.
  ApprenticeComparisonSummary = Struct.new(
    :answer_key, :window, :calls, :calls_without_answer_key, :agreement_rate, :disagreements, :label_coverage,
    :truncated, :counts, :comparison, :by_champion_answer, :by_apprentice_confidence,
    keyword_init: true
  )

  ApprenticeComparisonExample = Struct.new(
    :log_id, :call_id, :created_at, :category, :agree, :apprentice_answer, :champion_answer,
    :apprentice_confidence, :human_answer, :evidence, :human_feedback_id,
    keyword_init: true
  )

  # `pagination` counts `examples`, not `summary`.
  ApprenticeComparisonReport = Struct.new(:summary, :examples, :pagination, keyword_init: true)

  # Compares a Squishling apprentice (an LLM shadowing a Ruby implementation, the champion, which still
  # answers every call) with the champion, from what people did with the champion's answers. Requires the
  # client's **private** key. See docs/apprentice-comparison.md.
  class ApprenticeComparisonService < ApiService
    include ReadQuery

    ERROR_NOUN = "Apprentice comparison"

    def initialize
      super("v2/apprentice_comparisons")
    end

    # Window, filters, error semantics and the return value: docs/apprentice-comparison.md. Only the
    # options you pass are sent; `per` is the wire name of the page size.
    def get_apprentice_comparison(workload_id: nil, since: nil, until: nil, category: nil, answer_key: nil,
      page: nil, per: nil)
      query = {
        workload_id: workload_id,
        **window_params(since, binding.local_variable_get(:until)),
        category: category,
        answer_key: answer_key,
        page: page,
        per: per
      }.compact

      body, response = get_json_with_headers(list_url(query), ERROR_NOUN)
      build_report(ensure_json_object!(body, ERROR_NOUN), response, page: page, per: per)
    end

    private

    def build_report(body, response, page:, per:)
      examples = body.fetch(:examples) { malformed!(:examples) }
      raise Error, "#{ERROR_NOUN} response examples was not a JSON array" unless examples.is_a?(Array)

      ApprenticeComparisonReport.new(
        summary: build_summary(body.fetch(:summary) { malformed!(:summary) }),
        examples: examples.map { |row| build(ApprenticeComparisonExample, row, "example") },
        pagination: Pagination.from_headers(response, items: examples, page: page, per: per)
      ).freeze
    end

    def build_summary(raw)
      fields = require_members(ApprenticeComparisonSummary, raw, "summary")
      fields[:window] = build(ApprenticeComparisonWindow, fields[:window], "summary.window")
      fields[:comparison] = build(ApprenticeComparisonResult, fields[:comparison], "summary.comparison")
      ApprenticeComparisonSummary.new(**fields).freeze
    end

    def build(struct, raw, label)
      struct.new(**require_members(struct, raw, label)).freeze
    end

    # Keeps only the fields the struct names, so a field the server adds later does not break the read;
    # a missing one is a contract break, not a nil.
    def require_members(struct, raw, label)
      raise Error, "#{ERROR_NOUN} response #{label} was not a JSON object" unless raw.is_a?(Hash)

      missing = struct.members - raw.keys
      raise Error, "#{ERROR_NOUN} response #{label} is missing #{missing.join(', ')}" unless missing.empty?

      raw.slice(*struct.members)
    end

    def malformed!(field)
      raise Error, "#{ERROR_NOUN} response is missing #{field}"
    end
  end
end
