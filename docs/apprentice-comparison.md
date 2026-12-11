# Comparing a Squishling Apprentice With Its Ruby Implementation

`Coolhand::ApprenticeComparisonService#get_apprentice_comparison` compares a Squishling method run in
apprentice mode (an LLM shadowing the Ruby implementation, the champion, which still answers every call)
with the champion, using what people did with the champion's answers. It wraps
`GET /api/v2/apprentice_comparisons` and is read-only.

**Auth:** requires your **private** API key. The public key is refused with a `401`.

**Scoping:** the client is always derived from your API key. There is deliberately no `client_id` keyword.

```ruby
require "coolhand"

Coolhand.configure do |config|
  config.api_key = ENV.fetch("COOLHAND_PRIVATE_API_KEY")
end

report = Coolhand.apprentice_comparison_service.get_apprentice_comparison(
  workload_id: "xwjm0lgsdmy4",
  category: "unresolved_disagreement",
  per: 50
)
report.summary.comparison.verdict # => "insufficient_data"
report.examples.first.category    # => "unresolved_disagreement"
report.pagination.total_pages
```

## Options

Every keyword is optional, and only the ones you pass are sent.

| Keyword | Type | Notes |
|---|---|---|
| `workload_id:` | String | Workload hashid. An unknown workload is a `422`. |
| `since:` | Time, DateTime, Date or ISO8601 String | Start of the window. Default: 30 days before `until`. |
| `until:` | Time, DateTime, Date or ISO8601 String | End of the window. Default: now. `since` must be before `until`, at most 180 days apart. |
| `category:` | String | One of `both_right`, `apprentice_right`, `champion_right`, `both_wrong`, `weak_negative`, `unresolved_disagreement`, `agreement_unlabelled`. Filters `examples` only; `summary` is unaffected. An unknown value is a `422`. |
| `answer_key:` | String | The answer field compared. Default: the first field ending in `_id`. |
| `page:` | Integer | Page of `examples`. |
| `per:` | Integer | Examples per page (default 25, max 100). Sent as `per`. |

A `Time` is sent as ISO8601 UTC. A String is passed through for the server to validate; a `+hh:mm`
offset is percent-encoded.

## Return value

A frozen `Coolhand::ApprenticeComparisonReport` with:

- `summary` (`ApprenticeComparisonSummary`): `answer_key` (String or nil), `window` (`from`, `to`),
  `calls`, `calls_without_answer_key`, `agreement_rate` (Float or nil), `disagreements`,
  `label_coverage` (Float or nil), `truncated` (the server's call cap was hit, so `summary` covers only
  the newest calls in the window), `counts` (Hash of category to Integer), `comparison`
  (`ApprenticeComparisonResult`: `apprentice_right`, `champion_right`, `legacy_apprentice_right`,
  `decisive`, `min_decisive`, `p_value`, `verdict`), and the open-ended `by_champion_answer` and
  `by_apprentice_confidence` breakdowns, which are Symbol-keyed Hashes. `verdict` is one of
  `insufficient_data`, `no_difference`, `apprentice_better` or `champion_better`, computed by the server
  and never by the SDK.
- `examples`: one page of `ApprenticeComparisonExample` (`log_id`, `call_id`, `created_at`, `category`,
  `agree`, `apprentice_answer`, `champion_answer`, `apprentice_confidence`, `human_answer`, `evidence`,
  `human_feedback_id`). `unresolved_disagreement` examples come highest apprentice confidence first, the
  rest newest first.
- `pagination`: a `Coolhand::Pagination` read from the `X-Page`, `X-Per-Page`, `X-Total-Count` and
  `X-Total-Pages` headers. It counts `examples`, not `summary`.

A window with no apprentice calls is a normal result with `summary.calls` of `0` and no examples.

## Errors

`Coolhand::HttpError` carries `#status` and `#body` on a non-2xx response.

| status | when |
|---|---|
| `401` | No API key, an invalid key, or the public key. |
| `422` | An unknown `category` or `workload_id`, or a bad window. Body: `{ "errors": { "field": ["message"] } }`. |
| `504` | The comparison timed out. Shorten the window or pass `workload_id`. Retryable. |

A `504` is not an empty comparison. `Coolhand::Error` covers no API key configured, a transport failure,
and a body that does not match the shape above.
