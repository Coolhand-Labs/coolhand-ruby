# frozen_string_literal: true

require_relative "api_service"
require_relative "read_query"

module Coolhand
  # Read-only access to Coolhand's public catalog of LLM models and their pricing: the `inference_apis`
  # endpoints (`GET /api/v2/inference_apis` and `/:slug`). Rows stay plain Symbol-keyed Hashes so a field the
  # server adds later is not dropped in transit.
  #
  # Needs no API key, but anonymous callers are limited to 1 request per minute per IP (429 beyond that). Only
  # a configured private `api_key` (sent as `X-API-Key`) lifts the limit; a public key does not. The list is
  # not paginated and comes back whole, so cache the result. See docs/model-catalog.md.
  class ModelCatalogService < ApiService
    include ReadQuery

    ERROR_NOUN = "Model catalog"
    BLANK_SLUG_MESSAGE = "get_model: slug must be a non-empty string"
    # A flat Ransack key; anything else (`x][y`, `&`, `=`, spaces) would reshape the `q[<key>]` parameter.
    PREDICATE_KEY = /\A[A-Za-z0-9_]+\z/
    MAX_KEY_ECHO = 40

    # Keyword => Ransack key, for the filters that map to exactly one predicate.
    RANSACK_FILTERS = {
      source_api: "q[source_api_eq]",
      provider: "q[provider_eq]",
      model: "q[model_cont]",
      model_type: "q[model_type_eq]",
      sort: "q[s]"
    }.freeze

    def initialize
      super("v2/inference_apis")
    end

    # Lists models with their pricing. `source_api`, `provider` and `model_type` match exactly, `model`
    # matches a substring, `sort` is a Ransack sort such as `"per_input_cost asc"` (sent as
    # `q[s]`). `capability`, `input_modality` and `output_modality` take a String or an Array, sent
    # comma-joined. `available_for_bakeoff` and `include_deprecated` are booleans (the server includes
    # deprecated models unless `include_deprecated: false`). `predicates` is a Hash of any other Ransack
    # predicates, e.g. `{ per_input_cost_lt: 0.000001 }`, sent as `q[<key>]` (an Array value as `q[<key>][]`); a
    # predicate on the same key as a named filter (`provider_eq` and `provider:`) wins when its value is not an
    # Array, and a non-Hash raises {Coolhand::Error}. Blank String and list values count as omitted, as does
    # `nil`. Predicate keys must be flat names (letters, digits and underscores); any other key raises
    # {Coolhand::Error} before any request, even when its value is blank. Returns an Array of Symbol-keyed
    # Hashes; raises {Coolhand::HttpError} on a non-2xx response (400 for a bad filter, 429 when the
    # anonymous limit is exceeded). Every row carries its `:slug`, which is what {#get_model} takes.
    def search_models(source_api: nil, provider: nil, model: nil, model_type: nil, sort: nil, capability: nil,
      input_modality: nil, output_modality: nil, available_for_bakeoff: nil, include_deprecated: nil,
      predicates: {})
      filters = { source_api: source_api, provider: provider, model: model, model_type: model_type, sort: sort }
      lists = { capability: capability, input_modality: input_modality, output_modality: output_modality }
      flags = { available_for_bakeoff: available_for_bakeoff, include_deprecated: include_deprecated }

      models = get_json(list_url(search_params(filters, lists, flags, predicates)), ERROR_NOUN)
      raise Error, "#{ERROR_NOUN} response was not a JSON array" unless models.is_a?(Array)

      models
    end

    # One model by slug, with the full record: pricing, batch and reasoning costs, `pricing_tiers`,
    # `edge_model`, `downstep_model` and `history`. Raises {Coolhand::Error} before any request for a blank
    # slug, and {Coolhand::HttpError} (404) for an unknown one.
    def get_model(slug)
      get_json(resource_url(slug, BLANK_SLUG_MESSAGE), ERROR_NOUN)
    end

    protected

    def api_key_required?
      false
    end

    private

    def search_params(filters, lists, flags, predicates)
      params = {}
      filters.each { |name, value| params[RANSACK_FILTERS.fetch(name)] = value unless omitted?(value) }
      raise Error, "search_models: predicates must be a Hash" unless predicates.nil? || predicates.is_a?(Hash)

      predicates.to_h.each { |key, value| add_predicate(params, key, value) }
      lists.each { |name, value| params[name] = list_value(value) }
      flags.each { |name, value| params[name] = value }
      params.compact
    end

    # An Array is sent as `q[<key>][]` so Ransack reads it as one list (`_in`, `_not_in`).
    def add_predicate(params, key, value)
      check_predicate_key(key)
      if value.is_a?(Array)
        items = value.reject { |item| omitted?(item) }
        params["q[#{key}][]"] = items unless items.empty?
      elsif !omitted?(value)
        params["q[#{key}]"] = value
      end
    end

    def check_predicate_key(key)
      text = key.to_s
      return if text.valid_encoding? && text.match?(PREDICATE_KEY)

      raise Error, "search_models: invalid predicate key #{key.to_s[0, MAX_KEY_ECHO].inspect}; " \
                   "keys must contain only letters, digits and underscores"
    end

    def list_value(value)
      items = Array(value).reject { |item| omitted?(item) }
      items.map { |item| item.to_s.strip }.join(",") unless items.empty?
    end
  end
end
