# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require_relative "errors"

module Coolhand
  # The GET half of {ApiService}, plus the HTTP helpers {WriteRequests} shares, split out to keep
  # that class inside this repo's 200-line budget.
  #
  # Reads raise where the logging writes log-and-return-nil, on purpose: a write is instrumentation inline in
  # the host app's request, while a read's caller must tell a 404 from a timeout from an empty result.
  module ReadRequests
    # 60s is deliberate, not a slip: writes allow 5, but the server bounds each *statement* at 10s
    # and one response runs several. A tighter read timeout pre-empts the 504 callers should retry.
    READ_OPEN_TIMEOUT = 5
    READ_TIMEOUT = 60
    # A GET writes only its request line and headers, so a stalled write is a dead connection.
    READ_WRITE_TIMEOUT = 5

    # ERROR_BODY_LIMIT caps the message; this caps the body the exception object itself carries.
    RETAINED_ERROR_BODY_LIMIT = 8_000

    protected

    # `timeout` bounds the connect and the wait for the answer, each.
    def get_json(url, noun, timeout: READ_TIMEOUT)
      body, = get_json_with_headers(url, noun, timeout: timeout)
      body
    end

    # Also returns the response, for endpoints that carry pagination in headers rather than the body.
    def get_json_with_headers(url, noun, timeout: READ_TIMEOUT)
      if api_key_required? && !Coolhand.required_field?(api_key)
        raise Error, "#{noun} request failed: an API key is required"
      end

      response = perform_get(url, noun, timeout)

      raise_http_error(response, noun) unless response.is_a?(Net::HTTPSuccess)

      [parse_json_body(response.body, noun), response]
    end

    # Overridden by services over public endpoints, which work anonymously and send the key only if set.
    def api_key_required?
      true
    end

    def ensure_json_object!(result, noun)
      raise Error, "#{noun} response was not a JSON object" unless result.is_a?(Hash)

      result
    end

    private

    def perform_get(url, noun, timeout)
      uri = url.is_a?(URI::Generic) ? url : URI.parse(url.to_s)
      http = build_http(uri, timeout)

      request = Net::HTTP::Get.new(uri.request_uri)
      headers = { "Accept" => "application/json" }
      headers["X-API-Key"] = api_key if Coolhand.required_field?(api_key)
      apply_headers(request, headers)

      # Net::HTTP does not follow redirects, so a 3xx raises rather than replaying the API key at
      # an unapproved host. without_capture is the same recursion guard send_request uses.
      Coolhand.without_capture { http.request(request) }
    rescue StandardError => e
      raise Error, "#{noun} request failed: #{e.message}"
    end

    def build_http(uri, timeout = READ_TIMEOUT)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = (uri.scheme == "https")
      http.open_timeout = [READ_OPEN_TIMEOUT, timeout].min
      http.read_timeout = timeout
      http.write_timeout = READ_WRITE_TIMEOUT
      # A shortened timeout is a latency bound, which Net::HTTP's automatic retry of a GET after a read
      # timeout would double.
      http.max_retries = 0 if timeout < READ_TIMEOUT
      http
    end

    def raise_http_error(response, noun)
      raise HttpError.new(
        "#{noun} request failed (#{response.code}): #{format_error_body(response.body)}",
        status: response.code.to_i,
        body: retained_error_body(response.body)
      )
    end

    # Escapes to RFC 3986 unreserved, so an id carrying `/`, `?` or `#` cannot retarget the request.
    def escape_path_segment(value)
      URI::DEFAULT_PARSER.escape(value, /[^A-Za-z0-9\-._~]/)
    end

    def retained_error_body(body)
      return body if body.nil? || body.length <= RETAINED_ERROR_BODY_LIMIT

      "#{body[0, RETAINED_ERROR_BODY_LIMIT]}... [truncated]"
    end

    def parse_json_body(body, noun)
      JSON.parse(body.to_s, symbolize_names: true)
    rescue JSON::ParserError
      raise Error, "#{noun} response was not valid JSON: #{format_error_body(body)}"
    end
  end
end
