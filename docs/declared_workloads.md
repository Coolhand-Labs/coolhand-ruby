# Declaring workloads and templates

By default Coolhand works out which workload and template an LLM call belongs to by matching the log against known templates. If your code already knows (a service object, a prompt library, an adapter), declare it instead. A declared log skips matching entirely and is filed under the workload and template you named.

There are two parts:

- `Coolhand.with_context` stamps the LLM calls the gem captures automatically.
- `Coolhand.workload_service.upsert` and `Coolhand.template_service.upsert` create or update workloads and templates explicitly. They need your **private** API key.

## Declaring on captured calls

```ruby
Coolhand.with_context(
  reporter: "squishling",
  workload: { key: "Parser#call", name: "Parser#call", description: "Parses incoming tickets" },
  template: { key: "Parser#call/squish:L2", name: "Parser#call · squish L2" }
) do
  client.chat(...) # captured as usual, and sent with the declared identity
end
```

| Field | Accepts | Notes |
|---|---|---|
| `reporter` | String | Who is making the declaration, e.g. the library or app. Used when a record is first created. |
| `workload` | Hash: `id`, `key`, `name`, `description` | Needs an `id` or a `key`. Other keys are ignored. |
| `template` | Hash: `id`, `key`, `name` | Needs an `id` or a `key`. Other keys are ignored. |
| `client_unique_id` | String | Your own id for the request, so feedback can find it. See [Linking feedback to a request](#linking-feedback-to-a-request). |
| `experiment_key`, `arm`, `fingerprint`, `pair_id` | Strings (`pair_id` may also be a non-negative Integer) | The experiment arm the calls ran under, and for a shadow test the input they were made for. See [Experiment tags](#experiment-tags). |

- `id` refers to an existing record. `key` is a stable string of your choosing; Coolhand finds or creates the record with that key. On a template, `id` wins over `key`.
- `name`, `description` and `reporter` are used only when a record is **first created**. Declaring never renames or re-attributes an existing record; use `upsert` for that. A display name that is already taken gets a numeric suffix, and names such as "Unmatched" are reserved.
- A declaration with only a `workload` gets a default template keyed `<workload key>/default`. A template given by `key` needs a workload alongside it, either in the same block or an enclosing one.
- Keys are at most 255 characters, printable, and cannot start or end with whitespace or `/` or contain `//`. `#`, `:` and `·` are fine. Descriptions are cut to 1000 characters.
- Keys must be stable, so never put a request id or timestamp in one: each distinct key creates a record.
- A `workload` or `template` that is not a Hash, has neither `id` nor `key`, has an invalid key, or a template `key` with no workload raises `ArgumentError` before your block runs. The server would answer these with a `422` and **not save the log**.
- An unknown `id` (or one from another client) gets the same `422` and the log is not saved, so prefer `key`.

### Nesting

Blocks nest. Each field (`reporter`, `workload`, `template`, `client_unique_id`, and the experiment tag, see [Experiment tags](#experiment-tags)) is taken from the innermost block that sets it, and fields an inner block leaves out are inherited (with the one exception below):

```ruby
Coolhand.with_context(reporter: "my-app", workload: { key: "Parser#call" }) do
  Coolhand.with_context(template: { key: "Parser#call/summarize" }) do
    # reporter: "my-app", workload: Parser#call, template: Parser#call/summarize
  end
end
```

A template belongs to a workload, so an inner block that declares a `workload` without a `template` does not inherit the outer block's template. Declare both together when you change workload.

A `workload` or `template` Hash is replaced as a whole, not merged key by key. An inner `workload: { key: "b" }` inside an outer `workload: { id: "a" }` declares only `b`, rather than a mix of `id` and `key`.

### Linking feedback to a request

`client_unique_id` stamps an id of your own on every log captured in the block. Pass the same id to `create_feedback` so the feedback can be matched to that request exactly, instead of by fuzzy `original_output` comparison.

```ruby
Coolhand.with_context(workload: { key: "Triage#call" }, client_unique_id: "abc.1") do
  client.chat(...) # logged with client_unique_id "abc.1"
end

Coolhand.feedback_service.create_feedback(
  client_unique_id: "abc.1",
  sentiment: "dislike",
  revised_output: "..."
)
```

- It must be a non-blank String of at most 255 characters with no control or invisible characters. An invalid value is **ignored** rather than raised: your block still runs and the call is logged, just without the id.
- Use an id that is unique per request (e.g. `"<call_id>.<n>"`). Every call inside the block carries the same id, so wrap one LLM call per block when you need to tell them apart.
- Logs are sent in the background by default, so `create_feedback(client_unique_id:)` waits (up to 5 seconds) for the log with that id to finish sending before it sends the feedback; no `Coolhand.flush` is needed. If that log failed to send (remembered until a log with that id is sent successfully), the feedback is skipped and `create_feedback` returns `nil`. This only covers logs queued in the same process; when feedback is sent from another process, make sure the log was delivered first. Pass `raise_on_error: true` to get an exception instead of `nil` (see [docs/feedback.md](feedback.md#knowing-whether-feedback-was-delivered)).
- It travels as `llm_request_log.client_unique_id`, not inside `declared`, and it works without a `workload` or `template`.
- Matching happens on the Coolhand server, so whether the id is honoured depends on the server version. What happens when two logs share an id is also decided by the server.

### Experiment tags

`experiment_key:` and `arm:`, with an optional `fingerprint:` and, for a shadow test, an optional
`pair_id:`, tag every log captured in the block with the experiment arm it ran under. Coolhand uses the
tag to score the experiment and to keep a challenger's traffic apart from its template's dashboard. See
[Experiments](experiments.md).

```ruby
Coolhand.with_context(experiment_key: "TicketTriage#call/haiku_is_enough", arm: "challenger",
  fingerprint: "3f9a1c2b4d5e") do
  client.chat(...) # logged with declared.experiment = { key:, arm:, fingerprint: }
end
```

- The tag is one unit. `experiment_key` and `arm` go together; `fingerprint` and `pair_id` are optional
  (`nil` counts as not given). Squishling passes `"champion"` or `"challenger"` as the arm; an experiment you
  registered through the API names its own arms.
- `experiment_key` is at most 255 characters, `arm` at most 100 and `pair_id` at most 255. Each starts with a
  letter or digit and is made of ASCII letters, digits and `_.:#/?!-` (a non-negative Integer `pair_id` is
  sent as its digits). `fingerprint` is 1-64 lowercase hex characters.
- A missing or invalid tag (an invalid `pair_id` included) drops the whole tag and is **never raised**: your
  block still runs and its calls are logged without the tag. The first invalid tag in a process is logged;
  later ones are dropped without a warning, since apps wrap every call.
- An inner block that sets a tag replaces the outer one as a whole. One that sets none of the four
  inherits the outer tag, even when it declares a new workload or template. An inner block with an
  **invalid** tag clears the outer one, so its calls never count toward the outer arm.
- The tag travels as `llm_request_log.declared.experiment` and is sent even when no workload or template
  is declared. Older Coolhand servers ignore it.

#### Pairing a shadow test's calls

In a shadow test you run a candidate (a cheaper model, a new prompt) next to your production call on the
same input, and serve only the production answer. Give both calls the same `pair_id`, so Coolhand can
compare the two answers. Use a new `pair_id` for every input and never reuse one: each is paired only once,
so a bare record id would skip that record's later calls.

```ruby
pair_id = SecureRandom.uuid
served = Coolhand.with_context(experiment_key: "support/haiku", arm: "baseline", pair_id: pair_id) do
  client.chat(model: "claude-sonnet", ...)
end
Coolhand.with_context(experiment_key: "support/haiku", arm: "apprentice", pair_id: pair_id) do
  client.chat(model: "claude-haiku", ...) # recorded, never served
end
```

- Pass `pair_id` in the same block as `experiment_key` and `arm`. A block that sets only `pair_id` is an
  invalid tag: it is dropped and clears the outer tag.
- The apprentice call doesn't need to run on the request path. If you move it to a thread or a background
  job, call `with_context` inside it: the context is thread-local and isn't carried there.

Register the test first with `traffic_mode: "shadow"` (see [Experiments](experiments.md#shadow-tests)).
Coolhand pairs the two logs that share a `pair_id` and records whether their answers agree. A Coolhand
server that predates `pair_id` ignores it and keeps the rest of the tag, so the calls are logged on their
arms but never paired.

### Threads and background logging

The context is thread-local, like `Coolhand.with_capture`. It is also fiber-local, so it does not carry into threads, fibers, `Enumerator#next` blocks or async tasks you start inside the block; calls made there are captured without a declaration. The identity is read on the thread that made the LLM call, before the log is queued, so it survives `async_logging` (the default).

This matters for Fiber-scheduler concurrency such as [Async](https://github.com/socketry/async). Nothing raises: the call is logged, just without a workload or template.

```ruby
Coolhand.with_context(workload: { key: "Parser#call" }) do
  Async do
    client.chat(...) # runs in a new Fiber: captured with no declared workload
  end
end
```

`Coolhand.with_capture` and `Coolhand.without_capture` work the same way, so a `without_capture` block does not suppress calls made from a Fiber started inside it, and with `config.capture = false` a `with_capture` block does not enable them. To cover work that runs in another Fiber, open the block inside that Fiber:

```ruby
Async do
  Coolhand.with_context(workload: { key: "Parser#call" }) do
    client.chat(...) # captured with the declared workload
  end
end
```

### Public keys

Declarations made with a public key are capped per client at 200 workloads and 1,000 templates. Past the cap, Coolhand ignores the declaration, ingests the log normally, and returns a warning, which the gem prints unless `config.silent` is on. Server-supplied warnings are sanitized before printing (control and invisible characters removed, each entry cut at 500 characters, at most 5 printed per response). Declarations from a private key are not capped.

Older Coolhand servers ignore `declared`, so it is safe to use against them.

## Declaring on a class

Wrapping every call site in `with_context` does not suit passive capture. Include `Coolhand::Declarable` and declare the identity once, on the class. Wrapped methods run inside `with_context`, so everything above (nesting, precedence, async) applies unchanged.

```ruby
class ApplicationService
  include Coolhand::Declarable

  coolhand_workload reporter: "my-app"
  coolhand_declare_all
end

class Parser < ApplicationService
  def call(ticket) = client.chat(...) # workload "Parser#call", template "Parser#call"
end

class Summariser < ApplicationService
  coolhand_workload key: "Summariser" # one workload for every method; templates stay per method

  def call(ticket) = client.chat(...) # workload "Summariser", template "Summariser#call"
end
```

- `coolhand_declare :call, :other` wraps just those methods, whether they are defined before or after the line. `template:` takes a key or a `{ key:, name: }` Hash instead of the default `"ClassName#method"`: `coolhand_declare :call, template: "Parser#call/summarise"`.
- `coolhand_declare_all` wraps every public instance method defined after it, in the class and its subclasses, so put it at the top of the class body. Private and protected methods are left alone, however they are made private (`private def`, `private :name`, or a `private` section), as are attribute readers and writers and object-protocol methods such as `to_s`, `==` and `method_missing`. A method you name in `coolhand_declare` is wrapped regardless.
- The key uses the **runtime** class, so a method inherited from `ApplicationService` declares as `Parser#call` when called on a `Parser`. Anonymous classes are not declared.
- `coolhand_workload(key:, name:, description:, reporter:)` sets class-level defaults and is inherited by subclasses, field by field, with the nearest class winning. Without a `key`, each method gets its own workload, `ClassName#method`. `name` and `description` need a `key`, since one name shared by per-method workloads would collide.
- Services that call each other nest: the innermost wrapped method wins, and it brings its own template (see [Nesting](#nesting)).
- It only works where the LLM call runs on the same thread and fiber as the wrapped method (see [Threads and background logging](#threads-and-background-logging)).

## Rails auto-declare

For Rails apps, Coolhand can declare jobs and controller actions without touching their classes. It is off by default, because every distinct job and action becomes a workload.

```ruby
Coolhand.configure do |config|
  config.api_key = ENV.fetch("COOLHAND_API_KEY")
  config.auto_declare = [:active_job, :controller]
end
```

| Target | Wraps | Declares |
|---|---|---|
| `:active_job` | `around_perform` on `ActiveJob::Base` | `SummariseJob#perform`, reporter `rails` |
| `:controller` | `around_action` on `ActionController::Base` and `::API` | `UsersController#show`, reporter `rails` |

Coolhand must be loaded after Rails (the default with `Bundler.require` in a Rails app), otherwise the hooks are never registered. They are installed after your initializers have run, so `Coolhand.configure` can come before or after anything else. Anything declared inside the job or action (a `Declarable` service, a `with_context` block) takes precedence over the job or action declaration. With a public API key the per-client declaration cap applies (see [Public keys](#public-keys)), so enable only the targets you want as workloads.

## Creating and renaming explicitly

```ruby
Coolhand.configure { |config| config.api_key = ENV.fetch("COOLHAND_PRIVATE_API_KEY") }

workload = Coolhand.workload_service.upsert(
  key: "Parser#call", name: "Parser", description: "Parses incoming tickets", reporter: "my-app"
)

Coolhand.template_service.upsert(
  key: "Parser#call/summarize",
  workload: { key: "Parser#call" }, # or { id: workload[:id] }
  name: "Parser · summarize",
  reporter: "my-app"
)
```

- Both are `PUT .../by_key/<key>`: they create the record if the key is new and update it otherwise. The server answers `201` on create and `200` on update; both return the record as a Hash.
- The returned workload includes `:slug` (name-derived, `nil` until backfilled, changes on rename) and `:url` (the dashboard link). `upsert` takes the `key` only, never a slug; to fetch a workload by slug see [Reading Workloads](workload-search.md#get_workloadid).
- The key never changes. Calling `upsert` with the same key and a new `name` renames the record, and an update changes only the fields you send.
- A template needs a `workload` (`{ id: }` or `{ key: }`, sent to the server as `workload_id` / `workload_key`) when it is new. For an existing template, naming a different workload is a `422`.
- A key may contain `/`, `#`, `:` and other characters; the gem escapes it for the URL.

## Errors

`upsert` raises, unlike the logging writes. A non-2xx response raises `Coolhand::HttpError` whose `status` is the HTTP code (`401` for a missing or public key, `422` for an invalid key, a taken name, a missing or unknown workload, or a key held by a deprecated template, `504` if the server timed out). A blank key, or one made of `.` / `..` path segments, and transport failures raise `Coolhand::Error`; a `workload` that is not a Hash raises `ArgumentError`.

`config.debug_mode` does not suppress `upsert`: it changes server state, so it is always sent.
