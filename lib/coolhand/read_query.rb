# frozen_string_literal: true

require "date"
require "time"
require "uri"
require_relative "errors"
require_relative "pagination"

module Coolhand
  # URL building shared by the read services. Everything goes through `URI.encode_www_form`, so a
  # `+` UTC offset reaches the server as `%2B` instead of being read as a space.
  module ReadQuery
    protected

    def list_url(query)
      url_with_query(api_endpoint, query)
    end

    # A fixed collection action such as `failure_summary`; unlike `resource_url` there is no id to validate.
    def action_url(action, query = {})
      url_with_query("#{api_endpoint}/#{action}", query)
    end

    # GETs a list endpoint and wraps the JSON array and its pagination headers in `result_class`,
    # keyed by `rows_key` (the field the result struct names its rows by).
    def fetch_list(query, result_class, rows_key, page:, per:)
      noun = self.class::ERROR_NOUN
      rows, response = get_json_with_headers(list_url(query), noun)
      raise Error, "#{noun} response was not a JSON array" unless rows.is_a?(Array)

      result_class.new(
        rows_key => rows,
        pagination: Pagination.from_headers(response, items: rows, page: page, per: per)
      ).freeze
    end

    def resource_url(id, blank_message, query = {})
      raise Error, blank_message unless id.is_a?(String) && id.valid_encoding?

      trimmed = id.strip
      # A blank id resolves to the index route (bare array, not one record); a bare dot segment
      # retargets the request at another path. Neither would 404, so both are rejected here.
      raise Error, blank_message if trimmed.empty? || [".", ".."].include?(trimmed)

      url_with_query("#{api_endpoint}/#{escape_path_segment(trimmed)}", query)
    end

    # Nil, empty and whitespace-only values are treated as not given.
    def omitted?(value)
      value.nil? || value.to_s.strip.empty?
    end

    def url_with_query(url, query)
      uri = URI.parse(url)
      uri.query = URI.encode_www_form(query) unless query.empty?
      uri
    end

    # `until` is a reserved word, so a method taking an `until:` keyword cannot read it by name;
    # callers pass `binding.local_variable_get(:until)`.
    def window_params(since, until_)
      { since: time_param(:since, since), until: time_param(:until, until_) }
    end

    # Accepts Time, DateTime, Date or an ISO8601 String. Strings go through untouched so the server
    # stays the one validator. Raises ArgumentError before any request for anything else.
    def time_param(name, value)
      case value
      when nil, String then value
      when DateTime then utc_iso8601(value.to_time)
      when Time then utc_iso8601(value)
      when Date then value.iso8601
      else
        raise ArgumentError, "#{name} must be a Time, DateTime, Date or ISO8601 String, got #{value.class}"
      end
    end

    private

    # Whole seconds keep the plain form; a fractional instant keeps its microseconds so a window bound
    # is not silently truncated.
    def utc_iso8601(time)
      utc = time.getutc
      utc.subsec.zero? ? utc.iso8601 : utc.iso8601(6)
    end
  end
end
