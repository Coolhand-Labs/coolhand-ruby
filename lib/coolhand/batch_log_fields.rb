# frozen_string_literal: true

module Coolhand
  # The only batch fields the processors and WebhookInterceptor put in a log line. Webhook payloads
  # and batch info are provider-controlled and go verbatim to the host app's log drain, so a line
  # carries an id that passed its format check, a short status token and an exception class, never
  # the payload, a provider error message, or a parser message (which can quote payload text).
  module BatchLogFields
    module_function

    INVALID_ID = "invalid id"
    UNRECOGNIZED_STATUS = "unrecognized"
    # Real statuses are "in_progress" or "JOB_STATE_RUNNING"; anything else (control characters,
    # spaces, long text) is not worth quoting and could forge a log line.
    STATUS_PATTERN = /\A[A-Za-z_]{1,40}\z/

    EVENT_TYPE_PATTERN = /\A[A-Za-z_.]{1,60}\z/

    def id(value, pattern)
      safe_match?(value, pattern) ? value : INVALID_ID
    end

    def status(value)
      safe_match?(value, STATUS_PATTERN) ? value : UNRECOGNIZED_STATUS
    end

    # Event types look like "batch.completed" or "response.output_text.done".
    def event_type(value)
      safe_match?(value, EVENT_TYPE_PATTERN) ? value : UNRECOGNIZED_STATUS
    end

    # `JSON.parse` keeps invalid UTF-8 bytes, and matching a regexp against such a String raises. A
    # log helper must never raise (it runs inside `rescue` blocks), so a broken String just doesn't match.
    def safe_match?(value, pattern)
      value.is_a?(String) && value.valid_encoding? && value.match?(pattern)
    end

    def failure_line(provider, batch_id, error)
      "[Interceptor] Failed to process #{provider} batch results for #{batch_id}: #{error_class(error)}"
    end

    def error_class(error)
      error.class.name || "StandardError"
    end
  end
end
