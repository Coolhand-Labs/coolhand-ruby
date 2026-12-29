# Experiments (A/B Tests)

Coolhand tracks A/B tests ("experiments"): ones it detects in your traffic, ones you register over
the API, and ones [Squishling](https://github.com/Coolhand-Labs/squishling) runs on live calls. Coolhand
scores each one nightly against its `primary_metric` and records a verdict. The gem covers three parts,
all on `Coolhand.experiment_service`:

- **Register, read and end** experiments with your **private** API key.
- **The experiment service**: sends Squishling's registrations, exposures and endings in batches with
  the ingest (public) key, and checks whether an experiment should still run (`experiment_status`).
- **Experiment tags** on captured logs, so an arm can be scored on the calls you tag with it.

These need a Coolhand server with the experiment events API. Against an older one, the events are
dropped (`404`) and `experiment_status` returns `nil` with the ingest key.

## Register, read and end (private API key)

```ruby
experiments = Coolhand.experiment_service

experiment = experiments.register_experiment(
  key: "checkout-copy",
  name: "Shorter checkout copy",
  hypothesis: "Shorter copy gets better feedback",
  primary_metric: "feedback",
  evaluate_at: Time.utc(2026, 12, 21),
  arms: [
    { key: "control", role: "champion", template_id: "tmpl_hashid" },
    { key: "short", role: "challenger" } # scored on the logs you tag with it
  ]
)

result = experiments.list_experiments(status: "running", per: 50)
result.experiments # => [{ id:, key:, name:, status:, arms: [...], ... }]
result.pagination  # => #<struct Coolhand::Pagination current_page=1, ...>

experiments.get_experiment(experiment[:id])         # by hashid
experiments.get_experiment_by_key("checkout-copy")  # by your key
experiments.update_experiment(experiment[:id], status: "concluded")
```

| Method | Endpoint | Notes |
|---|---|---|
| `list_experiments(status:, origin:, kind:, workload_id:, q:, page:, per:)` | `GET /api/v2/experiments` | All filters optional. `status`: `running`, `concluded`, `cancelled`. `origin`: `detected`, `bakeoff`, `api`, `admin`, `squishling`. `kind`: `model`, `temperature`, `provider`, `mixed`, `prompt`, `bakeoff`, `custom`. `workload_id` is a hashid. `q` is a case-insensitive substring of the key or name; blank is ignored. `per` is at most 100 (default 25). Returns an `ExperimentListResult` (`experiments`, `pagination`); pagination is read from the `X-Page`, `X-Per-Page`, `X-Total-Count` and `X-Total-Pages` headers. |
| `get_experiment(id)` | `GET /api/v2/experiments/{id}` | Adds `result` (the last evaluation: `window`, `metrics`), `revisions` and each arm's `live` traffic to the list fields. `result` is `{}` until the first evaluation (see [Reading an evaluation](#reading-an-evaluation)). |
| `get_experiment_by_key(key)` | `GET /api/v2/experiments/by_key/{key}` | Each `/`-separated part of the key is escaped on its own (`TicketTriage#call/x?` becomes `TicketTriage%23call/x%3F`). A key with an empty, `.` or `..` part (`a/`, `a//b`, `a/../b`) can't be put in that path, so it raises `Coolhand::Error` before any request; read it by id instead. With the public (ingest) key it answers only for experiments Squishling reported, with the status fields alone (see [Should it still run?](#should-it-still-run)), and `404` for any other key. |
| `register_experiment(key:, name:, arms:, evaluate_at:, hypothesis:, kind:, primary_metric:, started_at:, workload_id:, traffic_mode:, comparator:)` | `POST /api/v2/experiments` | 2-10 `arms`, exactly one with `role: "champion"`. Each arm is a Hash: `key` and `role` (`champion`/`challenger`), and optionally `name`, `template_id`, `template_external_key`. `evaluate_at` is required unless `traffic_mode` is `"shadow"` (see [Shadow tests](#shadow-tests)). Returns the experiment (`201`). |
| `update_experiment(id, name:, hypothesis:, primary_metric:, evaluate_at:, status:)` | `PATCH /api/v2/experiments/{id}` | Sends only the fields you give. `status: "concluded"` or `"cancelled"` ends a running test; an ended test can't be reopened (`422`). Returns the experiment. |

`evaluate_at` and `started_at` take a `Time`, `DateTime`, `Date` or an ISO 8601 String; times are sent in
UTC. Anything else raises `ArgumentError` before the request.

Rows and bodies are plain Symbol-keyed Hashes with the API's field names: `id`, `key`, `name`,
`hypothesis`, `kind`, `origin`, `status`, `primary_metric`, `traffic_mode` (`split` or `shadow`),
`comparator`, `workload_id`, `started_at`, `evaluate_at`, `ended_at`, `evaluated_at`, `verdict` (`winner`,
`equivalent`, `inconclusive` or `nil`), `recommended_arm_key` and `arms`. Each arm has `key`, `name`, `role`,
`arm_type` (`template`, `metadata_tag`, `bakeoff_champion`, `bakeoff_challenger`, and in shadow tests `code`
and `apprentice_feedback`), `template_id` and `declared`. Timestamps are ISO 8601 UTC strings.

Like the gem's other read methods, these raise: `Coolhand::HttpError` (with `status` and the raw `body`)
for a non-2xx response, and `Coolhand::Error` for a network failure, a missing API key or a body that
isn't JSON.

| Status | When |
|---|---|
| `401` | Missing or invalid key, or the public key (except `get_experiment_by_key`, below) |
| `404` | Unknown id or key, or another client's |
| `422` | An unknown filter value, an invalid body (`{ "errors": { "field": ["message"] } }`), or reopening an ended test |

### Live traffic per arm

On the detail view (`get_experiment`, `get_experiment_by_key` with the private key, and what
`register_experiment` and `update_experiment` return) every arm has a `live` Hash: its traffic so far,
counted from its logs the way the next score will count them. The list does not carry it.

```ruby
experiments.get_experiment(id)[:arms].each do |arm|
  live = arm[:live]
  puts [arm[:key], live[:calls], live[:failures], live[:cost][:mean], live[:latency_ms][:mean],
        live[:latency_ms][:coverage]].inspect
end
```

`live` has `:as_of` (when it was computed), `:exposures` (what Squishling reported for the arm: `nil`
unless the experiment comes from Squishling, `0` for registered but none received yet),
`:first_exposure_at` and `:latest_exposure_at` (both nullable), `:calls`, `:failures`, and `:cost` and
`:latency_ms`, each `{ n:, total:, mean:, coverage: }`. `n` counts successful calls with a price or a
latency; `total` and `mean` are `nil` when there are none; `coverage` is the share (0 to 1) of the arm's
successful calls that carry the value, `nil` when there are no successful calls. A low `coverage` means
the value is not being captured on every call. To list the logs behind an arm, pass its
`declared.experiment` to `Coolhand.log_service.search_logs(experiment_key:, experiment_arm:)`.

An arm registered without a template is scored on tagged logs: tag its calls with the arm's
`declared.experiment` value (on the arm in the response), as described under
[Experiment tags](#experiment-tags-on-captured-logs).

### Reading an evaluation

`result` is `{}` until the first nightly evaluation has run. After that it has the `window` of traffic
it scored (`{ from:, to: }`) and, in `metrics`, every metric as a Hash of arm key to that arm's score:

```ruby
experiment = Coolhand.experiment_service.get_experiment(id)
(experiment[:result][:metrics] || {}).each do |metric, arms|
  arms.each do |arm, score|
    puts [metric, arm, score[:value], score[:delta], score[:confidence], score[:p_winner], score[:note]].join(" ")
  end
end
```

Every score has `n`, `value`, `delta` (against the champion), `z`, `confidence` (`0.9`, `0.95`, `0.99`
or `nil`), `p_winner` (the probability the arm is best) and `note` (why a difference wasn't tested:
`needs_participants`, `needs_conversions` or `no_variance`). Rate metrics (`correctness_pass_rate`,
`feedback`, `failures`) add `conversions`; average metrics (`correctness_score`, `cost`, `latency`) add
`mean` and `stddev`. Besides `confidence`, these can be `nil`: `value` when `n` is 0, `delta` for the
champion, `z` for the champion or when untested, `p_winner` until every arm has data, and `note`,
`mean` and `stddev`. Like every key in the body, metric names and arm keys are Symbols, so read an
arm's score with `result[:metrics][:cost][arm[:key].to_sym]`. Fields the server adds later, on the
experiment, in `result` or in a score, and enum values the gem doesn't list, are returned as they are,
so they reach you without a gem update.

### Shadow tests

A shadow test runs a candidate (the **apprentice**: a cheaper model, a new prompt) next to your production
LLM call (the **baseline**) on the same input, and serves only the baseline's answer. Register it with
`traffic_mode: "shadow"` and exactly two arms, keyed `baseline` (role `champion`) and `apprentice` (role
`challenger`), each on a template or on tagged logs:

```ruby
experiments.register_experiment(
  key: "support/haiku", name: "Haiku shadows Sonnet", kind: "model", traffic_mode: "shadow",
  comparator: { type: "fields", fields: ["label"] },
  arms: [
    { key: "baseline", role: "champion", template_external_key: "Support#answer" },
    { key: "apprentice", role: "challenger" }
  ]
)
```

Then tag both calls made for one input with the arm and the same `pair_id` (see
[Pairing a shadow test's calls](declared_workloads.md#pairing-a-shadow-tests-calls)). Coolhand pairs the two
logs of each `pair_id` and records whether their answers agree, by `comparator`:

| `comparator` | Agree when |
|---|---|
| omitted, or `{ type: "exact" }` | The whole answers are equal: as JSON when both are JSON (key order and whitespace don't matter), otherwise as text |
| `{ type: "fields", fields: [...] }` | The listed fields of two JSON objects are equal. A field is a name or a dotted path into objects and lists (`"answer.label"`, `"items.0.id"`); 1-20 fields |

With `exact`, two empty answers agree. With `fields`, two objects that have none of the listed fields set
agree, and a pair where either answer isn't a JSON object (an empty answer included) isn't compared: it
counts as neither agreeing nor disagreeing.

`evaluate_at` is optional for a shadow test: it has no end date, and `evaluate_at` is its next scoring
date. The response has `traffic_mode` and `comparator`, and a `declared` value on both arms.

## The experiment service (ingest key)

`register`, `expose` and `ended` take Squishling's experiment payloads and send them, unchanged, to
`POST /api/v2/experiment_events` with the key the gem is configured with. The ingest key is enough.
Squishling calls these itself once it finds `Coolhand.experiment_service`; you only need them to report
experiments of your own in the same format.

```ruby
service = Coolhand.experiment_service
service.register(type: "experiment.registered", experiment_key: key, fingerprint: fingerprint, ...)
service.expose(type: "experiment.exposure", experiment_key: key, fingerprint: fingerprint, arm: "challenger", ...)
service.ended(type: "experiment.ended", experiment_key: key, fingerprint: fingerprint, ended_at: ended_at)

Coolhand.flush # optional: pending events are also sent at process exit
```

- Each method serializes the event, queues it and returns `nil`; **nothing ever raises**. The
  event's `type` must match the method (`experiment.registered`, `experiment.exposure`,
  `experiment.ended`), or it is dropped with a warning. An event that can't be serialized as JSON, or
  is larger than the server's 128KB per-event limit, is dropped with a warning too. Because events are
  serialized when queued, changing your Hash afterwards doesn't change what is sent.
- Events go out from the same background worker as captured logs, taking turns with them one request
  at a time, so they are covered by `Coolhand.flush` and sent at process exit. With
  `config.async_logging = false` a call sends the events queued so far before it returns; a call made
  while another thread is already sending leaves its event for the next call, `Coolhand.flush` or the
  exit flush.
- Events queued while a request is in flight are sent together: up to 500 per request, at most 50 of
  them registrations and endings (the rest wait for the next request, in order), and under the
  server's 10MB body limit.
- A queued send that fails with a network error, `429` or `5xx` is retried once, after a second; inline
  sends are not retried, as with captured logs. The server dedupes exposures and endings and upserts
  registrations, so a resent batch is safe. Any other failure drops the batch and is logged, and (with
  async logging on) the next `Coolhand.flush` returns `false`.
- The server answers with one result per event. Each `rejected` one is logged by its type, experiment
  key and `call_id` (exposures) or `fingerprint` (registrations and endings), with the server's errors;
  the rest of the batch is unaffected.
- At most 10,000 events, and 32 MiB of serialized events, are held. Past either, new events are
  dropped, with one warning until the queue has drained.
- With `config.debug_mode`, batches are printed instead of sent.

Messages go through the gem's usual logging, so `config.silent = true` hides them. The event fields are
in the API reference (`Report Experiment Events`).

### Should it still run?

```ruby
status = Coolhand.experiment_service.experiment_status("TicketTriage#call/haiku_is_enough")
use_champion = status.nil? || status[:status] != "running"
```

`experiment_status(experiment_key)` reads `GET /api/v2/experiments/by_key/{key}` and returns

```ruby
{ key:, status:, started_at:, evaluate_at:, ended_at:,
  revisions: [{ fingerprint:, status:, traffic_percent:, registered_at:, ended_at: }] }
```

where `status` is `running`, `concluded` or `cancelled`, for the experiment and for each fingerprint.
It works with either key: with the ingest key the server answers only for experiments Squishling
reported, and with the private key the detail view is narrowed to the same fields. It returns `nil` for
an unknown key, any error or a timeout, and **never raises**. It waits at most 5 seconds each to connect, for
the TLS handshake and for the answer. Each answer is cached per key for 60 seconds (the server's `Cache-Control: max-age`);
`nil` for 5 seconds. Concurrent calls for one key share one request.

## Experiment tags on captured logs

Declare the arm a call ran under with `Coolhand.with_context`; every log captured inside is sent with
`declared.experiment = { key, arm, fingerprint, pair_id }` (the last two when given), even with no
workload or template declared.

```ruby
Coolhand.with_context(experiment_key: "TicketTriage#call/haiku_is_enough", arm: "challenger",
  fingerprint: "3f9a1c2b4d5e") do
  client.messages.create(...)
end
```

See [Declared Workloads → Experiment tags](declared_workloads.md#experiment-tags) for the rules.
