# Reading Logs (Search + Get)

`Coolhand::LogService` reads logs back out of Coolhand, with the per-log `cost` the dashboard shows.
The write side, `Coolhand.logger_service`, is a different class. It wraps three read-only endpoints:

| method | endpoint |
|---|---|
| `search_logs` | `GET /api/v2/llm_request_logs` |
| `get_log` | `GET /api/v2/llm_request_logs/{id}` |
| `failure_summary` | `GET /api/v2/llm_request_logs/failure_summary` |

All three require your **private** API key. The public key is write-only on this API and is rejected exactly
like an invalid one.

```ruby
require "coolhand"

Coolhand.configure do |config|
  config.api_key = ENV.fetch("COOLHAND_PRIVATE_API_KEY")
end

logs = Coolhand.log_service

# The ten most expensive logs of the last 30 days
result = logs.search_logs(since: Time.now.utc - (30 * 86_400), order: "cost_desc", per: 10)
result.logs.each { |log| puts "#{log[:id]} #{log[:model]} $#{log[:cost]}" }

detail = logs.get_log(result.logs.first[:id])
detail[:cost_breakdown][:input_cost]
```

## `search_logs`

All keywords are optional, and named after the wire parameters (`sort` maps to `q[s]`). Two wire
parameters are not exposed: the `q[source_api_in][]` array filter, so use the single-value `source_api`
keyword, and the `per_page` alias, since this gem only sends `per`.

| keyword | type | notes |
|---|---|---|
| `template_id`, `workload_id` | String | Hashids. One that does not decode, or that belongs to another client, is a `422`. |
| `system_prompt_contains`, `user_prompt_contains` | String | Case-insensitive substring. |
| `error_contains` | String | Case-insensitive substring of the failed request's error text. Pass a `failure_summary` `:error_pattern` to list the logs behind that pattern. |
| `model`, `source_api`, `source_api_result`, `source_application` | String | Exact match. `source_api_result` is `success`, `failed`, `operational` or `unmatched`. |
| `project_path` | String | Exact match against `metadata.project_path`. |
| `experiment_key` | String | Only logs tagged into this A/B test (`metadata.coolhand_declared.experiment_key`). |
| `experiment_arm` | String | Only logs tagged into this experiment arm (`metadata.coolhand_declared.arm`). Without `experiment_key` it matches that arm in every experiment. |
| `unmatched_only` | Boolean | Only logs with no template. |
| `days_back` | Integer | Last N days. Unset means unrestricted. Ignored when `since` is given; with only `until`, the window is `days_back` long ending at `until`. |
| `since`, `until` | Time, DateTime, Date or String | Bounds on `created_at`: `since` inclusive, `until` exclusive. See [Windows](workload-search.md#windows-since-and-until). |
| `min_cost` | Numeric | Only logs whose `cost` (USD) is at least this. `0` is sent. |
| `order` | String | `"cost_desc"` sorts by `cost`, highest first, replacing `sort`. Any other value is a `422` from the server. |
| `include_prompts` | Boolean | Adds `:system_prompt` and `:user_prompt`, each truncated to 500 characters. |
| `include_total` | Boolean | Asks the server for the `X-Total-*` headers. Off by default there (it skips a `COUNT(*)`). |
| `sort` | String | Ransack sort expression, sent as `q[s]`, e.g. `"created_at desc"`. |
| `page`, `per` | Integer | 1-based; `per` defaults to 25, max 100. |

`min_cost` and `order: "cost_desc"` only consider logs that can be priced (non-nil `cost`). The cost is
computed per log, so on a client with a lot of history combine them with `since` or `days_back`, or the
query can time out (`504`).

### Return value

A `Coolhand::LogSearchResult`, a `Struct` with `#logs` and `#pagination`. The response body is a bare
array, never wrapped. Rows are Symbol-keyed Hashes: `:id`, `:collector`, `:source_api`,
`:source_application`, `:metadata`, `:source_api_result`, `:model`, `:template_id`, `:template_name`,
`:input_tokens`, `:output_tokens`, `:latency_ms`, `:created_at`, `:updated_at`, `:ingest_evidence` and
`:cost`.

`:cost` is a Float in USD, or `nil` when the log has no tokens or its model has no pricing.

**Pagination without totals.** `X-Page` and `X-Per-Page` are always sent, but `X-Total-Count` and
`X-Total-Pages` only come with `include_total: true`. Without it, `pagination.total_count` and
`total_pages` are lower bounds the gem derives, not counts, and `has_next_page` is true when the page
came back full. Pass `include_total: true` when you need real totals.

## `get_log(id, section: nil, max_chars: nil, search_query: nil, include_thinking: nil, include_turn_metrics: nil)`

`id` is the log hashid. Returns the full log as a Symbol-keyed Hash: the list fields plus the prompts and
`:output`, and:

| field | type |
|---|---|
| `:url` | String: the log's dashboard path (`/c/<client>/llm_request_logs/<id>`) |
| `:cost` | Float or nil |
| `:cost_breakdown` | Hash or nil: `:total_cost`, `:input_cost`, `:output_cost`, `:cached_input_cost`, `:cache_creation_input_cost`, `:reasoning_output_cost` |

`section` (`"full"`, `"beginning"`, `"end"`), `max_chars` and `search_query` bound or search the content;
`include_thinking` adds `:thinking_response`, and `include_turn_metrics: true` adds `:turn_metrics`.
Truncation and search are reported back as `:truncated`, `:total_chars`, `:search_query` and `:matches`.
Only directly-collected logs are fetchable; internally generated records are a `404`.

`:turn_metrics` is the per-turn breakdown of a captured agent session: an Array with one Hash per user
message, `{ index, human, started_at, ended_at, assistant_requests, tool_calls, input_tokens,
output_tokens, cache_read_tokens, cache_creation_tokens }`. The timestamps and the four token counts
are nil when unknown. It is `nil` for a log that is not a captured session, and the key is absent
unless you ask for it. It holds no content, so it is still returned after the content scrub.

## `failure_summary(days_back: nil)`

```ruby
summary = Coolhand.log_service.failure_summary(days_back: 30)
summary[:error_breakdown].each { |p| puts "#{p[:category]} #{p[:count]} #{p[:error_pattern]}" }

# The logs behind the most frequent pattern
top = summary[:error_breakdown].first
Coolhand.log_service.search_logs(error_contains: top[:error_pattern]).logs if top
```

Rolls this client's recent failed requests up by error pattern (error text and `source_api`) and by
template, and sorts each pattern into whose problem it is. Failures inside a confirmed provider outage
are left out and counted in `:provider_outage_excluded_count`. Only directly-collected logs whose content
has not been removed by retention are counted.

`days_back` is the lookback in days (server default 7, max 36500). It is sent only when given and not
checked here, so `0` or a negative number is a `422` from the server.

Returns the response as one Symbol-keyed Hash, not paginated:

| key | type |
|---|---|
| `:client_id`, `:client_name` | String |
| `:days_analyzed`, `:total_failed_count`, `:provider_outage_excluded_count` | Integer |
| `:error_breakdown` | Array of the 50 most frequent patterns (below) |
| `:by_template` | Array of `:template_id` (String or nil), `:template_name`, `:failed_count`, `:error_patterns`, `:example_log_ids`, `:example_log_urls` |
| `:actionable_summary` | Hash: `:client_fixable_count`, `:server_side_count` |

Each `:error_breakdown` item has `:error_pattern`, `:source_api` (String or nil), `:count`,
`:first_seen_at`, `:last_seen_at` (ISO8601 Strings), `:category`, `:example_error_details`,
`:example_log_ids` (up to 3) and `:example_log_urls`. `:category` is `"client_error"` (a 4xx the caller
can fix), `"rate_limit"` (429), `"server_error"` (5xx), `"provider_error"` (no HTTP status) or
`"relayed_upstream"` (an upstream vendor's account or key error surfaced through a relay).

The totals and `:actionable_summary` count every pattern, not just the 50 listed. The API definition
types each `:by_template` `:error_patterns` item only as an open object; today it is `:category`,
`:count`, `:error` and `:source_api`, and any other key is optional.

## Errors

The read methods raise where the write methods log and return `nil`. `Coolhand::HttpError` carries
`#status` and `#body`.

| status | when |
|---|---|
| `401` | No API key, an invalid key, or the public key. |
| `404` | `get_log` only: unknown id, another client's log, or an internally generated record. |
| `422` | Bad `template_id`, `workload_id`, `days_back`, `since`, `until`, `min_cost`, `order` or `max_chars`. |
| `504` | The search or summary exceeded the statement timeout. Narrow the window (for `failure_summary`, a smaller `days_back`) and retry. |

`Coolhand::Error` covers no API key configured, a transport failure, a body that is not valid JSON, a
non-array list body, and a blank `id` passed to `get_log`. An unsupported `since`/`until` type raises
`ArgumentError` before any request.
