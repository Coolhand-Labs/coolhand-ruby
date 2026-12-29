# Advanced Configuration

## Self-Hosted Deployments

For compliance, data-residency, or cost reasons you can run your own Coolhand-compatible endpoint and point the SDK at it via `config.base_url`:

```ruby
Coolhand.configure do |config|
  config.api_key  = ENV['COOLHAND_API_KEY']
  config.base_url = ENV['COOLHAND_BASE_URL']  # e.g. "https://coolhand.internal.example.com/api"
end
```

When `base_url` is unset the SDK defaults to `https://coolhandlabs.com/api` and behaviour is unchanged.

**Response size limit:** the SDK holds about 50 MiB (counted after decompression) at most of a successful Coolhand API response. A larger body, or one whose `Content-Length` says so, cancels the download and raises `Coolhand::Error` from the methods that read or return data. Log, feedback and experiment-event sends are different: the server has already stored the data by then, so they still count as delivered, and an oversized response to one of them is treated as empty. Only the first 32 KB of an error response is read; the `Coolhand::HttpError` keeps its `status`, and its `body` is cut to 8,000 bytes.

**URL validation rules:**
- Any `https://` URL — required for production use
- `http://localhost` or `http://127.0.0.1` — accepted for local development only
- Non-HTTPS remote URLs are rejected: the SDK raises `Coolhand::Error` at configure time if `base_url` is set to a plain `http://` URL pointing at a non-localhost host

**Trailing slashes** are stripped automatically, so `"https://example.com/api/"` and `"https://example.com/api"` are equivalent.

---

## Debug Mode

`config.debug_mode` is a local-development aid: it prints every prepared payload to the console instead of sending it to the Coolhand API (or your self-hosted `base_url`), so you can inspect exactly what would be logged without an API key or network access.

```ruby
Coolhand.configure do |config|
  config.debug_mode = Rails.env.development?
end
```

**What changes when `debug_mode` is `true`:**
- No HTTP request is made — `create_log`, `create_feedback`, and `send_llm_request_log` all return `nil` and print the payload via `JSON.pretty_generate` instead.
- Capture is forced on for every request, including inside a `Coolhand.without_capture` block and when `config.capture = false`. This is intentional — debug mode is meant to show you everything, not respect capture suppression — so don't leave it enabled in an environment where you rely on `without_capture` to keep specific calls out of the logs.
- Header and URL sanitization (`[REDACTED]` API keys/tokens, redacted `key=`/`token=`/`code=` query params, `;key=` matrix params and bare `?value` query segments; URL fragments are dropped; rate-limit headers such as `x-ratelimit-remaining-tokens` are kept) still applies to the printed payload, exactly as it would to a real request.

Because it forces capture unconditionally and prints full request/response bodies to the console, only enable `debug_mode` in development — never in production or in an environment handling real user data.

## URL Redaction

Every URL Coolhand logs (the request URL, URLs inside `Location`/`Referer`-style headers and URL-valued body fields) has these credentials scrubbed: userinfo (`https://user:pw@host`), sensitive query parameters (`key=`, `token=`, `code=`, `X-Amz-Signature=`, and similar), `;key=value` matrix parameters and bare `?value` query segments. URL fragments are dropped.

**Limit:** path segments are logged as received. Redacting arbitrary segments would mangle model names, versions and deployment names, so a credential that sits in the URL path (a Telegram-style `/bot<id>:<token>/...` URL, an `sk-...` key, a custom proxy token such as `/t/9f8a7c.../v1`) is not detected. If your gateway puts a secret in the URL path, move it to a header or a query parameter named `key`/`token`, or exclude that endpoint with `exclude_api_patterns`.

## Body Redaction

Besides headers and URLs, Coolhand redacts credentials in the JSON body of both the request and the response before anything is sent. A redacted value becomes `[REDACTED]`; the rest of the body is untouched.

- **String values under these keys, at any depth:** `authorization`, `authorization_token`, `access_token`, `refresh_token`, `id_token`, `api_key`, `client_secret`, `private_key`, `secret_key`, `password`, `x-api-key`, `secret`, `secret_access_key`, `aws_secret_access_key`, `session_token`, `bearer_token`. Names match exactly, ignoring case and any `_`, `-` or space (so `apiKey` and `API-Key` match, `total_tokens` does not). Only string values, and the string elements of an array held under one of these keys (`{"api_key": ["sk-1"]}`), are redacted, so a tool JSON Schema with a property named `api_key` or `token` is left as is.
- **URL-valued fields:** a string under the key `url`, `server_url`, `image_url`, `file_url` or `endpoint` (same name matching, any depth) that is a single absolute URL has embedded credentials scrubbed: userinfo (`https://user:pw@host`) and query parameters whose name looks secret (matched as a case-insensitive substring, so `key=`, `X-Amz-Signature=` and `X-Amz-Credential=` match but so do `keyword=` and `author=`). A URL that cannot be parsed loses its userinfo, query and fragment. The URL is otherwise kept. Prose that merely contains a URL, `data:` URIs and relative paths are left as is. A bare `token` key is never redacted, since logprobs use `{"token": "Hello"}`.
- **Remote MCP servers:** OpenAI `tools[].authorization` and Anthropic `mcp_servers[].authorization_token`. Every string value in the `headers` map of an OpenAI MCP tool (`type: "mcp"` or a `server_url` is present) is redacted too.
- **Realtime ephemeral keys:** the `value` of a `client_secret` object (`expires_at` is kept), and the `value` of a client-secret response that has a numeric `expires_at` beside it.
- **Azure OpenAI On Your Data:** under a `data_sources` (or `dataSources`) key at any depth, key/token/secret/password-style fields are redacted, and credentials embedded in URL values (userinfo, `key=`/`sas=` query params) are scrubbed.

Limits:
- A secret that is part of a URL's path (for example `https://actions.zapier.com/mcp/SECRET/sse`) cannot be detected generically and is sent as is.
- Parsed JSON objects and arrays are walked as described above. Subtrees nested more than 100 levels deep are replaced with `[REDACTED]`.
- A raw String body is checked in two cases (plus the fallback for JSON that does not parse, next): JSON text (e.g. a webhook body that is a JSON string) is parsed, redacted and re-serialized, and the JSON object/array payload on each `data:` line of a streamed (server-sent event) response is redacted the same way. A JSON payload is always re-serialized (compact, a repeated key keeps its last value), even when nothing in it was redacted, so its whitespace and string escapes may differ from the original and numbers are normalized to double precision (integers of any size are kept). Provider streams are compact JSON already, so they usually come through identical.
- JSON that does not parse, typically a stream cut off mid-line (see [Abandoned Streams](#abandoned-streams-stream_incomplete)), cannot be re-serialized, so it is kept as received except that the value of every credential-named string pair (the same key list and name matching as above) is replaced with `[REDACTED]` in place, including a value that was cut off before its closing quote. Only the key list is scrubbed: redactions that depend on the structure around a key are applied only to JSON that parses, namely URL-valued fields (so the userinfo and secret query parameters of any URL field in such a body are logged as received), the `client_secret` object form and the Realtime `{"value", "expires_at"}` ephemeral key, MCP tool `headers` maps, and Azure `data_sources`. The scan relies on the quoting being well formed up to the cut (as in any truncated stream), so a value after an unescaped quote inside an earlier string is not found, and only whitespace is recognized between a key, its colon and its value, so a pair with a JSON comment in between (some JSON parser versions accept them) is not found.
- Everything else in a String is sent as received: plain text, `[DONE]`, `event:`/`id:`/`retry:` and comment lines, a `data:` line that is not a JSON object or array, a JSON payload split across several `data:` lines (the continuation lines are not scanned), and newline-delimited JSON streams (no `data:` prefix), except that a whole body starting with `{` or `[` that does not parse as one document, such as a newline-delimited stream, gets the credential-named string scrub described above. Secrets inside free text such as model output are never detected.
- A String JSON payload nested more than 100 levels deep is replaced with `{"_coolhand_capture_skipped": "nesting_too_deep"}` (as JSON text, since it replaces text). If redacting a payload (or a whole String body) fails for any reason, it is replaced with `{"_coolhand_capture_skipped": "redaction_failed"}` rather than logged unchecked.
- Streamed bodies are capped by `max_captured_body_bytes` (see [Body Capture Limits](#body-capture-limits)) before redaction, so an over-limit stream is logged as the `body_too_large` placeholder and never scanned.

Webhooks sent with `Coolhand.logger_service.forward_webhook` get the same redaction on `webhook_body` and `response_body`, after the existing binary-field filtering. Webhook bodies are not subject to the capture cap.

## Asynchronous Logging

By default Coolhand ships each captured request to its API from background worker threads (one for per-request logs, a separate one for batch jobs), so a slow or unreachable Coolhand backend never adds latency to your own LLM calls. The request-path work is limited to capturing and sanitizing the payload.

```ruby
Coolhand.configure do |config|
  config.async_logging = false # default: true — send inline, in the intercepted call's request path
end
```

**How it behaves:**
- The queue is bounded at 1,000 pending logs and at 64 MiB of captured request and response bodies (counted as the bodies' serialized size, not the whole log; per lane, and batch jobs, which hold no captured bodies of their own, count as zero). If Coolhand is down long enough to fill it, the *oldest* pending logs are dropped (with a log line) until the new one fits, rather than blocking your app or growing memory; the next `Coolhand.flush` then returns `false`. With the default `max_captured_body_bytes` (1 MB per body) the byte bound is what applies once logs are large: about 33 logs with both bodies at the limit. Batch jobs use their own lane, so a long-running batch never delays or evicts per-request logs.
- A forked process (Puma/Unicorn workers, Spring) starts its own worker automatically.
- Pending logs are flushed at process exit (up to 5 seconds in total, so a batch job still running at exit may be only partly logged). In a short-lived script, or to wait explicitly, call `Coolhand.flush(timeout: 5)` — it returns `true` once everything has been sent, and `false` if the timeout elapsed first **or** a log could not be delivered (see the retry bullet below).
- A queued log send that fails with a transient error (a connect failure or connect timeout, or HTTP 429/502/503) is retried twice with a short backoff (so during an outage each queued log can hold its lane for a few extra seconds). Failures where the log may already be stored (a read timeout, a connection reset, a 504) and other 4xx errors are not retried. A log that could not be delivered (a send that failed after retries, a queued job that raised, or a log dropped because the queue was full) makes the next `Coolhand.flush` return `false` (once; it reports failures since the previous flush). Inline sends (`async_logging = false`) are never retried.
- OpenAI and Vertex batch results are processed as a single background job per batch.
- `config.debug_mode` always runs inline so printed payloads appear in order.
- Logs queued but not yet sent are lost if the process is killed hard (`kill -9`, OOM). Set `async_logging = false` if you need delivery before each call returns.

## Body Capture Limits

To avoid holding large uploads (batch JSONL files, fine-tune corpora, audio for transcription) and large responses in memory and shipping them to Coolhand in full, `config.max_captured_body_bytes` caps how much of a request body and of a response body gets captured. Set it to `nil` to disable the cap (a non-Integer or negative value is ignored and the default is used):

```ruby
Coolhand.configure do |config|
  config.max_captured_body_bytes = 2_000_000 # default: 1_000_000 (1 MB)
end
```

**What happens at the limits:**
- A request body whose `Content-Type` doesn't look like JSON (e.g. `multipart/form-data`, `audio/mpeg`) is never read into memory for capture — the log entry gets a placeholder (`{"_coolhand_capture_skipped" => "non_json_content_type", ...}`) instead of the body. This is intentional: an opaque binary blob isn't human/LLM-readable in Coolhand's UI anyway.
- A JSON (or content-type-unset) body larger than the configured limit is replaced with a placeholder (`{"_coolhand_capture_skipped" => "body_too_large", ...}`) instead of being logged in full.
- A request body streamed via `body_stream` whose `Content-Length` is already over the limit is skipped without being read into memory at all.
- A chunked `body_stream` request (no `Content-Length`) is never read ahead for capture. Coolhand sits in front of the stream and copies the bytes Net::HTTP reads for the wire, keeping at most `max_captured_body_bytes` of them; once the limit is crossed it keeps only a byte count, so memory stays bounded however large the upload is. If the body is over the limit the log gets the `body_too_large` placeholder (`size_bytes` is the bytes sent). If the stream was not read to its end (for example the connection was refused, or the server rejected the request before the body was sent), the log gets `{"_coolhand_capture_skipped" => "body_stream_incomplete", "size_bytes" => ...}`, since there is no complete body to log. A chunked source that `IO.copy_stream` reads by path (a `String` path or a `Pathname`) is not tapped; its log gets `{"_coolhand_capture_skipped" => "unsupported_body_stream"}`. Your stream is read once, by Net::HTTP, exactly as without Coolhand, and is back on the request object afterwards. While the request is being sent, `req.body_stream` is a read-only proxy offering only `read` (and `readpartial` when your stream has it); anything else called on it during the send (such as `rewind` or `size`, from other HTTP instrumentation running inside Coolhand's `request`) raises `NoMethodError`.
- OpenAI and Vertex batch results ([OpenAI](openai.md), [Vertex](vertex.md)) are capped per item: an item's request body and its response body are each replaced by the same `body_too_large` placeholder when larger than the limit, so one huge item doesn't inflate the others or the memory held while a batch is logged. A body that can't be measured is replaced by `{"_coolhand_capture_skipped" => "nesting_too_deep"}` (nested more than 100 levels) or `{"_coolhand_capture_skipped" => "unserializable_body"}` (for example `NaN`/`Infinity` values) instead, and the rest of the batch is still logged.
- A response body larger than the limit is replaced with the same kind of placeholder (`{"_coolhand_capture_skipped" => "body_too_large", "size_bytes" => ..., "max_bytes" => ..., "content_type" => ...}`). For a streamed response (`read_body` with a block) Coolhand stops buffering once the limit is crossed, so memory use stays bounded; `size_bytes` is the number of bytes seen while streaming.

In every case, only the *captured log entry* is affected — the real request to the LLM provider always sends the complete, untruncated body, and your code always receives the complete response (every streamed chunk is passed to your block untouched).

## Abandoned Streams (`stream_incomplete`)

A streamed response (a `Net::HTTP#request` block that reads the body through a block-form `read_body`, which is what the OpenAI, Anthropic and Gemini Ruby clients use under the hood) that your code stops reading before it ends is logged with whatever had arrived, and `raw_request.stream_incomplete: true`. A response read to its end is sent without the field. The backend then nulls latency, and nulls token counts unless the provider's final usage event is in the captured body; Coolhand never computes tokens, cost or latency for a partial body.

A stream is marked when the body was not read to its end because:
- your `read_body` block (or the SDK's) `break`s or `throw`s out of it, including right after the provider's terminator (`data: [DONE]`): only reading the body to its end counts as complete
- your streaming block raises
- the connection drops or times out mid-body (`EOFError`, `Errno::ECONNRESET`, `Net::ReadTimeout`, ...); the error still propagates to your code as before

Nothing is marked when no part of the body had arrived yet (for example the connection drops before the first chunk, or the block is left before reading): there is no partial body, so the log is the same as before, including the error record for a failure. When a stream fails mid-body (your streaming block raises, or the connection drops), the log holds the partial body and the status of the response, not the exception: its class and message are not recorded. Only one record is sent per call. The `body_too_large` cap is independent of the marker: a body truncated by the cap but read to its end is not marked, and one that is both truncated and abandoned is. The capture buffer is released as soon as the record is sent.

Limits: a bare `break` out of a `read_body` block can leave Net::HTTP itself waiting out its read timeout (60 seconds by default) when it lands partway through a chunk of a keep-alive connection, because Net::HTTP then tries to drain a half-read body. This happens with plain Net::HTTP too, without Coolhand loaded; to stop reading a live stream, `throw` or `return` out of the whole request so the connection is closed. By default (`ignore_eof`) Net::HTTP does not raise when a response with a `Content-Length` (or one that ends by closing the connection) is cut short, so those are logged as complete. Chunks are captured as Net::HTTP delivers them (already decompressed), so a cut-off gzip body is logged as the text received so far.

## Custom Intercept Addresses

By default Coolhand captures requests to a built-in list of LLM API hosts (OpenAI, Anthropic, Google Gemini, ElevenLabs, GitHub Models, and more). To capture a custom endpoint — an internal proxy, a self-hosted model server, or a third-party gateway — override `intercept_addresses`:

```ruby
Coolhand.configure do |config|
  config.api_key = ENV['COOLHAND_API_KEY']
  config.intercept_addresses = [
    'my-llm-proxy.internal',
    'api.openai.com',      # include the defaults you still want
    'api.anthropic.com',
  ]
end
```

Setting `intercept_addresses` **replaces** the default list entirely, so include any default hosts you still need.

The default list can be found in `Coolhand::Configuration::DEFAULT_INTERCEPT_ADDRESSES`.

Each entry is matched against the request's parsed host (optionally with a port and path prefix, see below) — an exact match, or a dot-boundary suffix match (`my-llm-proxy.internal` also matches `eu.my-llm-proxy.internal`) — case-insensitively. A single `*` in an entry matches exactly one host label, e.g. `bedrock-runtime.*.amazonaws.com`. A wildcard entry is an exact host match with no implicit subdomains, so each Amazon Bedrock runtime host is listed separately: `bedrock-runtime.*.amazonaws.com`, `bedrock-runtime.*.amazonaws.com.cn`, `bedrock-runtime.*.api.aws` (dual-stack/IPv6), and the FIPS hosts `bedrock-runtime-fips.*.amazonaws.com` and `bedrock-runtime-fips.*.api.aws`. Hosts outside that set need their own entry — the endpoint-specific DNS name of a VPC interface endpoint (`vpce-….bedrock-runtime.…`; PrivateLink callers with private DNS enabled still address the standard regional host and are already covered), the aws-cn dual-stack shape (`bedrock-runtime.*.api.amazonwebservices.com.cn`) and the Agents for Amazon Bedrock runtime (`bedrock-agent-runtime.*.amazonaws.com`, which serves `InvokeAgent` and `RetrieveAndGenerate`) are not covered by the defaults. Entries are never matched against the full URL, so query strings that merely mention a host can't trigger a false match.

An entry can also pin a port (`host:port`) and/or a path (`host/path`, or `host:port/path`), and then a request must match all of them. Cohere, TypeSafe and Ollama are defaulted this way: `api.cohere.com/v2/chat`, `api.typesafe.ai/v1/systemone`, and `*:11434/api/chat` (plus `/api/generate`, `/api/embed`, `/api/embeddings`, also for `127.0.0.1`). Ollama has no fixed host, so its defaults require Ollama's default port *and* an Ollama path — an app's own unrelated `/api/chat` on another host or port is not captured. To capture an Ollama server on a dotted host or IP, or a non-default port, add entries such as `192.168.1.5:11434/api/chat` or `ollama.internal:8080/api/chat`. An IPv6 loopback server (`[::1]:11434`) is already covered by the defaults.

Path-anchoring is also how the Azure defaults work: multi-service hosts like `cognitiveservices.azure.com/openai/` (Azure AI Services, where Speech, Vision, Language and Content Safety share a domain with LLM inference) only match paths under the given prefix, after the host itself has matched.

**Note on Azure ML managed online endpoints:** `inference.ml.azure.com` and `inference.ml.azure.us` are intentionally captured *without* a path anchor. Every Azure ML managed online endpoint scores at `/score` regardless of what model sits behind it, so there's no path that distinguishes an LLM deployment from a tabular or vision one — this gem chooses to capture broadly rather than silently miss LLM deployments. If that over-captures for your setup, override `intercept_addresses` to a custom list omitting these two entries.

A small number of Google API endpoints use a colon-suffixed path (e.g. `.../gemini-pro:generateContent`) with no host of their own. Those live in the separate `intercept_path_patterns` setting (default: `Coolhand::Configuration::DEFAULT_INTERCEPT_PATH_PATTERNS`) and, unlike `intercept_addresses`, are only checked against the end of the path of requests whose host is already `googleapis.com` or a subdomain of it (a request matches when its normalized path, query string excluded, ends with the pattern; a Cloud Storage object whose name merely contains `:generateContent` mid-name is not captured, though one whose name ends with it still is) — and only when `intercept_addresses` still includes at least one `googleapis.com` host. If you override `intercept_addresses` to a list with no Google hosts, `intercept_path_patterns` has no effect and Google API traffic is not captured at all.

`intercept_addresses` is a required allow-list — nothing is captured unless its host matches an entry here. Because of that, `config.intercept_addresses = []` is **not** a supported way to disable capture (it's ignored, with a warning logged, and the previous value is kept). To disable capture entirely, use `config.enabled = false` or `config.capture = false` instead — see [Capture Control](#capture-control) below.

## Excluding API Patterns

`config.exclude_api_patterns` is a deny-list checked *after* `intercept_addresses` allows a request through — a match against the request's path is skipped and never forwarded as an `llm_request_log`. It defaults to a small built-in list (see `Coolhand::Configuration::DEFAULT_EXCLUDE_API_PATTERNS`) that suppresses Vertex AI batch job management noise (`/batchPredictionJobs/`) and OpenAI-compatible control-plane paths (file, batch, fine-tuning and model-listing management under `/openai/` and `/openai/v1/`) that aren't inference traffic. Those `/openai/` patterns apply to every intercepted host that exposes an OpenAI-compatible surface, Azure OpenAI Service and Amazon Bedrock alike, so narrowing them for one provider narrows them for both.

```ruby
Coolhand.configure do |config|
  config.exclude_api_patterns << "/myOperationalPath/"    # extend the defaults
  # config.exclude_api_patterns = ["/only_this/"]          # replace the defaults entirely
  # config.exclude_api_patterns = []                       # disable exclusion entirely
end
```

Before `exclude_api_patterns`, path-anchored `intercept_addresses` entries (like `api.cohere.com/v2/chat`, see above) and `intercept_path_patterns` are compared, the request path is normalized for matching only (the URL that is sent and logged is unchanged): repeated `/` are collapsed, `.` and `..` segments are resolved (never above the root), and percent-escapes of unreserved characters (`A-Z a-z 0-9 - . _ ~`) are decoded, so `/openai//files`, `/openai/./files` and `/openai/%66iles` are excluded just like `/openai/files`. Reserved escapes such as `%2F` stay encoded, and path matching remains case-sensitive. Case-sensitivity is deliberate, and the default patterns are written in the providers' canonical lowercase spelling; we have not verified that every covered provider rejects differently-cased paths. If a provider, or a gateway in front of it, routes paths case-insensitively, add the extra spellings to `exclude_api_patterns` yourself. Your own patterns are compared literally, so write them in normalized form; an exclude pattern also fails closed, matching if either the raw or the normalized path contains it.

Unlike `intercept_addresses`, `exclude_api_patterns` genuinely supports `= []` — since it only narrows an allow-list that already passed, an empty deny-list just means "exclude nothing," which is safe.

## Capture Control

`config.enabled` and `config.capture` are the supported ways to turn capture off entirely — see the Configuration Parameters table in the [README](../README.md#configuration-options).
