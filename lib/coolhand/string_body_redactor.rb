# frozen_string_literal: true

module Coolhand
  # Redacts credentials in raw String bodies, which BodyRedactor's tree walk never sees: a streamed
  # (server-sent event) response arrives as one String of `data: {...}` lines, and a webhook body
  # may be raw JSON text. Each JSON object/array payload is parsed, run through BodyRedactor and
  # re-serialized; text that is not JSON (plain text, `[DONE]`, `event:` and comment lines) is left
  # byte for byte. JSON that fails to parse (typically a stream cut off mid-line) cannot be
  # re-serialized, so each credential-named string value in it is scrubbed in place instead: the
  # rest of the partial text is kept, and an unterminated value is scrubbed to the end of the text.
  # A JSON payload is always re-serialized, even when nothing in it needed redacting: JSON.parse
  # keeps only the last of a repeated key, so "nothing changed" cannot be trusted to mean "no
  # credential in the original text".
  module StringBodyRedactor
    module_function

    NESTING_MARKER = { "_coolhand_capture_skipped" => "nesting_too_deep" }.freeze
    FAILED_MARKER = { "_coolhand_capture_skipped" => "redaction_failed" }.freeze

    # A `data:` field at the start of a line (LF, CRLF or bare CR), or after a byte order mark,
    # which the SSE spec ignores. Whitespace after the colon is captured apart from the payload so
    # a rewritten line keeps its own.
    DATA_LINE = /(?<![^\r\n\uFEFF])data:([ \t]*)([^\r\n]*)/
    JSON_CONTAINER = /\A\uFEFF?\s*[\[{]/
    # One JSON string literal; it ends at its closing quote, or at the end of the text when it was
    # cut off (possibly right after a backslash).
    STRING_LITERAL = /"(?:[^"\\]|\\.)*(?:"|\\?\z)/m
    # The leading run of an array's elements that are string literals or bare scalars (numbers,
    # `true`, `null`); a nested object or array ends the run.
    ARRAY_ELEMENTS = /(?:\s*(?:#{STRING_LITERAL}|[^\s,"\[\]{}]+)(?:\s*,)?)*/
    # Scans JSON text that may not parse, one string literal at a time: a `"key": "value"` or
    # `"key": [` pair (first alternative; the key is group 1, the separator group 2, the leading
    # elements of an array value group 3) or any other string literal (second alternative,
    # consumed whole so a quote inside it never starts a new match and the scan stays linear even
    # when a regex engine does not memoize, as before Ruby 3.2).
    STRING_PAIR = /("(?:[^"\\]|\\.)*")(\s*:\s*)(?:#{STRING_LITERAL}|\[(#{ARRAY_ELEMENTS}))|#{STRING_LITERAL}/m

    def redact(body)
      text = utf8_text(body)
      json = redacted_json(text) if text.match?(JSON_CONTAINER)
      json || redact_stream(body, text)
    rescue StandardError => e
      # Fail closed: never log a body that could not be checked. The message is left out because
      # a parser error can quote the payload.
      Coolhand.log "❌ Error redacting string body: #{e.class}"
      FAILED_MARKER
    end

    # Captured bodies are UTF-8, but a binary-tagged, other-encoded or invalid-UTF-8 String (a
    # webhook body can be any of them) is not worth a failure: inspect a UTF-8 working copy, with
    # invalid bytes replaced, so every line can still be checked.
    def utf8_text(body)
      text = case body.encoding
             when Encoding::UTF_8 then body
             when Encoding::BINARY then body.dup.force_encoding(Encoding::UTF_8)
             else body.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
      text.valid_encoding? ? text : text.scrub
    end

    # One pass with gsub (linear in the body); the original String is returned when no line differs
    # once re-serialized (providers emit compact JSON, so a clean stream usually round-trips as is).
    # Text that starts like JSON but did not parse as one document (a body cut off mid-value) also
    # has its credential-named string values scrubbed.
    def redact_stream(body, text)
      redacted = text.gsub(DATA_LINE) do |line|
        match = Regexp.last_match
        payload = redact_payload(match[2])
        next line if payload.nil? || payload == match[2]

        "data:#{match[1]}#{payload}"
      end
      redacted = scrub_credential_strings(redacted) if text.match?(JSON_CONTAINER)
      redacted == text ? body : redacted
    end

    # The redacted text of a `data:` payload, or nil when it is not JSON-looking and stays as is.
    def redact_payload(payload)
      return unless payload.match?(JSON_CONTAINER)

      redacted_json(payload) || scrub_credential_strings(payload)
    end

    # Fallback for JSON text that did not parse: replaces the value of every credential-named
    # string pair (see BodyRedactor::CREDENTIAL_BODY_KEYS) without needing a valid document, and
    # the string elements at the start of an array under such a key. URL-valued keys and
    # `client_secret` objects are only handled for parsed JSON.
    def scrub_credential_strings(text)
      text.gsub(STRING_PAIR) do |pair|
        match = Regexp.last_match
        next pair unless match[1] && credential_key?(match[1])

        "#{match[1]}#{match[2]}#{scrubbed_value(match[3])}"
      end
    end

    # `array_elements` is the captured text after `[` when the value is an array, nil for a string.
    def scrubbed_value(array_elements)
      redacted = JSON.generate(BaseInterceptor::REDACTED)
      array_elements ? "[#{array_elements.gsub(STRING_LITERAL, redacted)}" : redacted
    end

    # `quoted_key` is a JSON string literal, so decode it (`"\u0061pi_key"` names `api_key`).
    def credential_key?(quoted_key)
      BodyRedactor::CREDENTIAL_BODY_KEYS.include?(BodyRedactor.normalize_body_key(decode_key(quoted_key)))
    end

    # A literal the JSON parser rejects (an invalid escape such as `\_`, a raw control character)
    # is decoded leniently, the way older JSON versions did: `\uXXXX` becomes its character and any
    # other backslash is dropped, so `"api\_key"` still names `api_key` and its value is scrubbed.
    # `scrub` because a lone low surrogate (`"\udc00"`) parses to an invalid UTF-8 String, which
    # String#delete would reject and fail the whole body closed instead of just this one key.
    def decode_key(quoted_key)
      JSON.parse(quoted_key).scrub
    rescue JSON::ParserError
      quoted_key[1..-2].gsub(/\\(?:u(\h{4})|(.))/m) do
        hex, char = Regexp.last_match.captures
        hex ? [hex.hex].pack("U") : char
      end.scrub
    end

    # The redacted, re-serialized JSON; nil when the text is not a parseable JSON object/array
    # (callers fall back to scrub_credential_strings for the unparseable case). Anything else that
    # goes wrong yields a `redaction_failed` marker rather than the unchecked text.
    def redacted_json(text)
      # NaN/Infinity are not JSON, but some servers emit them; a payload that failed to parse
      # would be logged unredacted next to its credential-named fields.
      parsed = JSON.parse(text.delete_prefix("\uFEFF"), allow_nan: true)
      return unless parsed.is_a?(Hash) || parsed.is_a?(Array)

      redacted = BodyRedactor.redact(parsed)
      JSON.generate(redacted, allow_nan: true)
    rescue JSON::NestingError
      JSON.generate(NESTING_MARKER)
    rescue JSON::ParserError
      nil
    rescue StandardError => e
      # e.g. a string with a lone surrogate that parses but cannot be serialized: fail closed for
      # this payload alone so the rest of the body is still redacted.
      Coolhand.log "❌ Error redacting JSON payload: #{e.class}"
      JSON.generate(FAILED_MARKER)
    end
  end
end
