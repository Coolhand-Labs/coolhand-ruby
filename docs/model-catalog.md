# Searching the Model Catalog

`Coolhand::ModelCatalogService` reads Coolhand's catalog of LLM models and their pricing. On the wire the
resource is `inference_apis` (`GET /api/v2/inference_apis` and `/:slug`). It is read-only.

**Auth:** none required, but anonymous callers are limited to **1 request per minute per IP**:

```ruby
require "coolhand"

catalog = Coolhand.model_catalog_service # works with Coolhand.configure never called
```

- No key configured: no `X-API-Key` header is sent, and the calls work, limited to 1 request per minute per IP.
  Beyond that the server answers `429` ("Rate limit exceeded. Maximum 1 request per minute.").
- Only your **private** API key lifts the limit: configure it with `config.api_key = "your-private-key"`. A
  public API key does not lift it (it is meant to be published, so it cannot prove identity). The configured
  key is sent as `X-API-Key`; a key the server does not recognise is a `401`, raised and not retried anonymously.
- The whole catalog comes back in one call, so cache the result instead of calling repeatedly.

## `search_models`

```ruby
models = catalog.search_models(provider: "OpenAI", capability: %w[vision tools], sort: "per_input_cost asc")

models.each { |m| puts "#{m[:slug]}: #{m[:per_input_cost_per_token]} per input token" }

model = catalog.get_model(models.first[:slug]) # every row carries the slug `get_model` takes; a second call within a minute needs a private `api_key`
```

### Keywords

All optional. `nil`, blank strings and blank list items count as omitted (a boolean is omitted only when `nil`).

| keyword | type | sent as |
|---|---|---|
| `source_api` | String | `q[source_api_eq]` |
| `provider` | String | `q[provider_eq]` |
| `model` | String | `q[model_cont]` (substring match) |
| `model_type` | String | `q[model_type_eq]` |
| `sort` | String | `q[s]`, e.g. `"per_input_cost asc"` |
| `capability` | String or Array | `capability`, comma-joined |
| `input_modality` | String or Array | `input_modality`, comma-joined |
| `output_modality` | String or Array | `output_modality`, comma-joined |
| `available_for_bakeoff` | true / false | `available_for_bakeoff`; `false` is sent |
| `include_deprecated` | true / false | `include_deprecated`; the server includes deprecated models by default, `false` is sent and hides them |
| `predicates` | Hash | each pair as `q[<key>]`; an Array value as `q[<key>][]` |

`predicates` is the escape hatch for any other Ransack predicate. If a predicate names the same key as a
keyword (`provider_eq` and `provider:`), the predicate wins, unless its value is an Array (both are sent). A
`predicates` that is not a Hash raises `Coolhand::Error` before any request, and so does a key that is not a flat name such as `per_input_cost_lt` (letters, digits and underscores only), even when its value is blank. The server allows these fields:
`source_api`, `model`, `display_name`, `provider`, `deprecated_at`, `updated_at`, `per_input_cost`,
`per_output_cost`, `per_input_cost_batch`, `per_output_cost_batch`, `per_cached_input_cost`,
`per_reasoning_output_cost`, `slug`, `model_type`, `size_tier`, `context_window`, `max_output_tokens`,
`weights_access`, `weights_license` and `knowledge_cutoff`, combined with a Ransack predicate suffix:

```ruby
catalog.search_models(predicates: { context_window_gteq: 200_000, per_input_cost_lt: 0.000001 })
```

### Return value

An Array of Symbol-keyed Hashes, one per model (the list is not paginated). Every row includes its `:slug`, so
`get_model(row[:slug])` works directly on a result. Fields include `:slug`,
`:source_api`, `:provider`, `:model`, `:context_window`, `:per_input_cost_per_token` and
`:per_output_cost_per_token`. Rows are returned as the server sent them, so a field added later is not
dropped.

## `get_model(slug)`

```ruby
model = catalog.get_model("gpt-4o-mini")
model[:pricing_tiers]
model[:history]
```

Returns the full record: pricing, batch and reasoning costs, `pricing_tiers`, `edge_model`,
`downstep_model` and `history`. The slug is escaped as a single path segment. Raises `Coolhand::Error` before
any request if `slug` is blank or a bare `.`/`..`. An unknown slug raises `Coolhand::HttpError` with
`status` 404.

## Errors

These are read methods, so they raise where the logging writes log and return `nil`. A network failure, a
non-JSON body, or a list response that is not a JSON array raises `Coolhand::Error`. A non-2xx response raises
`Coolhand::HttpError`, whose `status` holds the HTTP status code and `body` the (truncated) response body:
`400` for a bad filter, `401` for an invalid key, `404` for an unknown slug, `429` when the anonymous rate limit (1 request per minute per IP) is exceeded.

## Verifying against a live server

`spec/live/coolhand_model_catalog_live_spec.rb` runs against a real server, sending no key unless `COOLHAND_SPEC_LIVE_API_KEY` is set. It makes five requests, so a server enforcing the anonymous limit needs that key:

```bash
COOLHAND_SPEC_LIVE_BASE_URL=http://127.0.0.1:3000/api bundle exec rspec spec/live/coolhand_model_catalog_live_spec.rb
```
