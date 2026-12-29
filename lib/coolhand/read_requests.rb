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

    # How much of a response body is held in memory. The Coolhand API answers in kilobytes, so a body
    # this large means a misconfigured or compromised `base_url` (or a proxy in front of it); the read
    # stops and the connection closes rather than buffering without limit. Counted after decompression.
    MAX_RESPONSE_BYTES = 50 * 1024 * 1024

    # How much of a failed response's body is read: only the start is shown or retained, so the rest of
    # the download is not worth waiting for. More than 4 * RETAINED_ERROR_BODY_LIMIT characters' worth of
    # bytes cannot fit in the retained body, so a body cut here is always marked as truncated.
    ERROR_BODY_READ_LIMIT = (4 * RETAINED_ERROR_BODY_LIMIT) + 1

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

      response, body = perform_get(url, noun, timeout)

      raise_http_error(response, body, noun) unless response.is_a?(Net::HTTPSuccess)

      [parse_json_body(body, noun), response]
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

    # [response, body]: the body is read here, capped, rather than left to Net::HTTP to buffer.
    def perform_get(url, noun, timeout)
      uri = url.is_a?(URI::Generic) ? url : URI.parse(url.to_s)
      http = build_http(uri, timeout)

      request = Net::HTTP::Get.new(uri.request_uri)
      headers = { "Accept" => "application/json" }
      headers["X-API-Key"] = api_key if Coolhand.required_field?(api_key)
      apply_headers(request, headers)

      # Net::HTTP does not follow redirects, so a 3xx raises rather than replaying the API key at
      # an unapproved host. capped_request has the same recursion guard send_request uses.
      capped_request(http, request)
    rescue StandardError => e
      raise Error, "#{noun} request failed: #{e.message}"
    end

    # Sends the request and returns [response, body], reading at most MAX_RESPONSE_BYTES of a success
    # body (raising {Coolhand::Error} past it, or when Content-Length already says so) and at most
    # ERROR_BODY_READ_LIMIT of any other. With `discard_oversized`, a success body past the cap is
    # dropped (the body is "") instead of raising, for a caller that must treat the response as received.
    # Use the returned body, never `response.body`: the response has no body of its own, since it was
    # read through a block.
    def capped_request(http, request, discard_oversized: false)
      response = body = nil
      # The block form streams the body, so the read can be abandoned. That takes a throw out of the
      # request, not a `break` out of the read: after a `break` Net::HTTP reads the rest of the body
      # itself. The throw unwinds through Net::HTTP, which closes the connection.
      cut_short = catch(:coolhand_body_cut_short) do
        Coolhand.without_capture do
          http.request(request) do |res|
            response = res
            body = read_capped_body(res, discard_oversized)
          end
        end
        nil
      end
      [response, body || cut_short]
    end

    def read_capped_body(response, discard_oversized)
      success = response.is_a?(Net::HTTPSuccess)
      limit = success ? MAX_RESPONSE_BYTES : ERROR_BODY_READ_LIMIT
      abandon_oversized(discard_oversized) if success && response["Content-Length"].to_i > limit

      buffer = String.new(encoding: Encoding::BINARY)
      response.read_body do |chunk|
        buffer << chunk
        next if buffer.bytesize <= limit

        success ? abandon_oversized(discard_oversized) : throw(:coolhand_body_cut_short, buffer.byteslice(0, limit))
      end
      buffer
    end

    # Never returns: it ends the read by raising, or by throwing the empty body to #capped_request.
    def abandon_oversized(discard)
      raise Error, "response body is larger than #{MAX_RESPONSE_BYTES} bytes" unless discard

      throw :coolhand_body_cut_short, +""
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

    def raise_http_error(response, body, noun)
      raise HttpError.new(
        "#{noun} request failed (#{response.code}): #{format_error_body(body)}",
        status: response.code.to_i,
        body: retained_error_body(body)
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
