# Reading Optimizations (List + Get)

`Coolhand::OptimizationService` reads the optimizations Coolhand proposes for your workloads and shows
how each one ended: completed (and by what route) or dismissed (and when). It wraps two read-only
endpoints; there are no write endpoints, and it does not change the
[feedback-link](feedback-links.md) service.

| method | endpoint |
|---|---|
| `list_optimizations` | `GET /api/v2/optimizations` |
| `get_optimization` | `GET /api/v2/optimizations/{id}` |

Both require your **private** API key; the public key returns `401`. The client is derived from the
key, so there is no `client_id` keyword.

```ruby
require "coolhand"

Coolhand.configure do |config|
  config.api_key = ENV.fetch("COOLHAND_PRIVATE_API_KEY")
end

optimizations = Coolhand.optimization_service

result = optimizations.list_optimizations(status: "completed", sort_by: "created_at_desc", per: 50)
result.optimizations.each { |o| puts "#{o[:title]}: #{o[:completion_source]} at #{o[:completed_at]}" }

optimization = optimizations.get_optimization(result.optimizations.first[:id])
```

## `list_optimizations(status: nil, optimization_type: nil, category: nil, template_id: nil, workload_id: nil, optimization_id: nil, search: nil, days_back: nil, sort_by: nil, page: nil, per: nil)`

Every keyword is optional and is sent only when given. The server validates the values; an unknown
one is a `422`.

| keyword | notes |
|---|---|
| `status` | `draft`, `proposed`, `dismissed`, `completed`, `queued`. |
| `optimization_type` | `improvement`, `suggestion`, `setup`, `error_fix`, `operational`, `wildcard_report`. |
| `category` | `cost_reduction`, `quality_improvement`, `maintenance`, `feature_suggestion`, `best_practices`, `model_deprecation`, `system_one_migration`, `task_decomposition`, `runtime_tool_install`. |
| `template_id` | Hashid; only optimizations on this template. |
| `workload_id` | Hashid; only optimizations on templates in this workload. |
| `optimization_id` | Hashid; only this optimization. |
| `search` | Case-insensitive substring match against the title, analysis or plan. |
| `days_back` | Integer; created (or reopened) within this many days. |
| `sort_by` | `impact_desc` (default), `complexity_asc`, `created_at_desc`. |
| `page` | 1-based. |
| `per` | Default 25, max 100, enforced server-side. The SDK sends `per`, never `per_page`. |

Returns a `Coolhand::OptimizationListResult` (`#optimizations`, `#pagination`). The endpoint renders a
bare array; `pagination` is a `Coolhand::Pagination` read from the `X-Page`, `X-Per-Page`,
`X-Total-Count` and `X-Total-Pages` response headers, the same as the other list calls.

## `get_optimization(id)`

`id` is the hashid string. A blank id or a bare `.` / `..` raises `Coolhand::Error` before any
request, and any other id is percent-encoded as one path segment. Returns the list fields plus
`:agent_instructions` (a markdown String) while the optimization is `proposed`.

## Fields

Rows are plain Symbol-keyed Hashes, handed back as the API rendered them. Always present:

| field | value |
|---|---|
| `:id` | Hashid String. |
| `:title` | String. |
| `:status` | `draft`, `proposed`, `dismissed`, `completed` or `queued`. |
| `:optimization_type` | One of the types above. |
| `:category` | One of the categories above, or `nil`. |
| `:complexity` | `low_complexity`, `medium_complexity`, `high_complexity` or `nil`. |
| `:impact` | `low_impact`, `medium_impact`, `high_impact` or `nil`. |
| `:client_name`, `:template_id`, `:template_name`, `:workload_name` | String or `nil`. |
| `:created_at` | ISO 8601 UTC String. |

The fields below are **omitted** when they do not apply, never `nil`: test with `key?`, and do not
read a missing key as an empty value.

| field | present when |
|---|---|
| `:optimization_thesis` | It has one. |
| `:dismissal_explanation` | Dismissed with an explanation. |
| `:reason_code` | A dismissal reason was recorded: `not_relevant`, `already_done`, `wrong_analysis`, `insufficient_context`, `too_risky`, `not_now` or `other`. |
| `:dismissed_by`, `:completed_by` | A known person: `{ name:, type: }` with `type` `"user"` or `"coolhand"`. |
| `:reopen_explanation`, `:reopened_at` | It was reopened once. |
| `:warnings` | Something needs a reviewer's attention: an Array of `{ kind:, message:, created_at: }` plus keys that depend on `kind` (`reason`, `feedback_ids`, `feedback_workload_ids` for `cross_workload_link`; `pr_url` for `pr_closed_unmerged`). The server may add kinds, so do not treat `kind` as a closed set. |
| `:pr_number`, `:pr_url` | A pull or merge request is linked. |
| `:assignment` | A proposed optimization someone is working on: `{ assigned_to:, assigned_at:, days_ago:, stale:, work_item_url: }` (`work_item_url` optional). |
| `:work_item_url` | Completed only. |
| `:completion_note` | A completion note exists. |
| `:completion_source` | Completed only: `detected` (seen in LLM traffic), `fixed_by_client` (an agent or person reported it, or the fix was found already merged in your repository), `merged_change_suggestion` (a Coolhand change suggestion was merged) or `manual` (completed by hand). |
| `:completed_at` | Completed only. ISO 8601 UTC String. |
| `:dismissed_at` | Dismissed only. ISO 8601 UTC String. |
| `:agent_instructions` | `get_optimization` only, and only while `proposed`. |

## Errors

Both methods raise on failure, like the other read methods. A non-2xx response is a
`Coolhand::HttpError` whose `#status` holds the HTTP status:

| status | when |
|---|---|
| `401` | Missing, invalid or public API key. |
| `404` | An id filter or `get_optimization` id that is not this client's (identical to not existing). |
| `422` | `list_optimizations` only: an invalid `sort_by`, `status`, `optimization_type`, `category` or `days_back`. |
| `504` | A query exceeded the statement timeout. Retryable: narrow the filters or lower `per`. |
