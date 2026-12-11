# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "socket"

RSpec.describe Coolhand::ExperimentService do
  let(:endpoint) { "https://coolhandlabs.com/api/v2/experiments" }
  let(:service) { Coolhand.experiment_service }
  let(:json_headers) { { "Content-Type" => "application/json" } }
  let(:arms) do
    [
      { key: "control", name: "Control", role: "champion", arm_type: "template", template_id: "t1", declared: nil },
      { key: "short", name: "short", role: "challenger", arm_type: "metadata_tag", template_id: nil,
        declared: { experiment: { key: "checkout-copy", arm: "short" } } }
    ]
  end
  let(:experiment) do
    {
      id: "e7x2mn4qk1zz", key: "checkout-copy", name: "Shorter checkout copy", hypothesis: nil, kind: "custom",
      origin: "api", status: "running", primary_metric: "feedback", workload_id: nil,
      started_at: "2026-12-01T00:00:00Z", evaluate_at: "2026-12-21T00:00:00Z", ended_at: nil, evaluated_at: nil,
      verdict: nil, recommended_arm_key: nil, arms: arms
    }
  end
  let(:live) do
    {
      as_of: "2026-12-09T14:02:31Z", exposures: 120, first_exposure_at: "2026-12-01T09:20:00Z",
      latest_exposure_at: "2026-12-09T13:59:12Z", calls: 118, failures: 3,
      cost: { n: 112, total: 0.4704, mean: 0.0042, coverage: 0.9739 },
      latency_ms: { n: 115, total: 212_750, mean: 1850, coverage: 1 }
    }
  end
  let(:detail) do
    experiment.merge(result: {}, revisions: [],
      arms: arms.map { |arm| arm.merge(live: live) })
  end
  # A real evaluated show response for a two-arm test (issue #270).
  let(:evaluated) do
    {
      window: { from: "2026-12-04T14:02:30Z", to: "2026-12-09T14:02:31Z" },
      metrics: {
        correctness_pass_rate: {
          champion: rate(400, 352, 0.88, p_winner: 0.7879),
          challenger: rate(380, 327, 0.860526, z: -0.81, delta: -0.019474, p_winner: 0.2121)
        },
        feedback: {
          champion: rate(120, 96, 0.8, p_winner: 0.6935),
          challenger: rate(110, 85, 0.772727, z: -0.505, delta: -0.027273, p_winner: 0.3065)
        },
        failures: {
          champion: rate(400, 6, 0.015, p_winner: 0.419),
          challenger: rate(380, 5, 0.013158, z: -0.218, delta: -0.001842, p_winner: 0.581)
        },
        correctness_score: {
          champion: average(400, 4.4, 0.7, p_winner: 0.9676),
          challenger: average(380, 4.3, 0.8, z: -1.854, delta: -0.1, p_winner: 0.0324, confidence: 0.9)
        },
        cost: {
          champion: average(394, 0.0042, 0.0011, p_winner: 0.0),
          challenger: average(375, 0.0009, 0.0003, z: -57.35, delta: -0.0033, p_winner: 1.0, confidence: 0.99)
        },
        latency: {
          champion: average(394, 1850.0, 420.0, p_winner: 0.0),
          challenger: average(375, 910.0, 260.0, z: -37.511, delta: -940.0, p_winner: 1.0, confidence: 0.99)
        }
      }
    }
  end

  def rate(n, conversions, value, **rest)
    { n: n, conversions: conversions, value: value, z: nil, delta: nil, p_winner: nil, confidence: nil, note: nil,
      **rest }
  end

  def average(n, mean, stddev, **rest)
    { n: n, mean: mean, stddev: stddev, value: mean, z: nil, delta: nil, p_winner: nil, confidence: nil, note: nil,
      **rest }
  end

  before do
    Coolhand.configure do |config|
      config.api_key = "test-private-key"
      config.silent = true
      config.enabled = false
    end
  end

  it "is what Coolhand.experiment_service returns" do
    expect(Coolhand.experiment_service).to be_a(described_class)
  end

  describe "#list_experiments" do
    it "sends the filters and returns the rows with pagination from the headers" do
      stub = stub_request(:get, endpoint)
        .with(query: { status: "running", origin: "api", kind: "custom", workload_id: "w1", page: "2", per: "10" },
          headers: { "X-API-Key" => "test-private-key" })
        .to_return(status: 200, body: [experiment].to_json,
          headers: json_headers.merge("X-Page" => "2", "X-Per-Page" => "10", "X-Total-Count" => "11",
            "X-Total-Pages" => "2"))

      result = service.list_experiments(status: "running", origin: "api", kind: "custom", workload_id: "w1",
        page: 2, per: 10)

      expect(stub).to have_been_requested
      expect(result.experiments).to eq([experiment])
      expect(result.pagination.to_h).to include(current_page: 2, per_page: 10, total_count: 11, total_pages: 2,
        has_next_page: false, has_prev_page: true)
    end

    it "sends q to search the key and name alongside the other filters" do
      stub = stub_request(:get, endpoint).with(query: { q: "checkout copy", status: "running" })
        .to_return(status: 200, body: [experiment].to_json, headers: json_headers)

      expect(service.list_experiments(q: "checkout copy", status: "running").experiments).to eq([experiment])
      expect(stub).to have_been_requested
    end

    it "leaves live off the listed arms" do
      stub_request(:get, endpoint).to_return(status: 200, body: [experiment].to_json, headers: json_headers)

      arms = service.list_experiments.experiments.flat_map { |row| row[:arms] }

      expect(arms).not_to be_empty
      expect(arms).to all(satisfy { |arm| !arm.key?(:live) })
    end

    it "sends no query for no filters" do
      stub = stub_request(:get, endpoint).to_return(status: 200, body: "[]", headers: json_headers)

      expect(service.list_experiments.experiments).to eq([])
      expect(stub).to have_been_requested
    end

    it "raises an HttpError carrying the status and errors for an unknown filter value" do
      stub_request(:get, endpoint).with(query: { status: "paused" })
        .to_return(status: 422, body: { errors: { status: ["must be one of: running, concluded, cancelled"] } }.to_json)

      expect { service.list_experiments(status: "paused") }.to raise_error(Coolhand::HttpError) { |e|
        expect(e.status).to eq(422)
        expect(JSON.parse(e.body)["errors"]).to have_key("status")
      }
    end

    it "returns rows with fields and enum values it does not know unchanged" do
      row = experiment.merge(kind: "shadow", primary_metric: "agreement_rate", verdict: "ready_to_promote",
        assessment: { opinion: "keep_running" })
      stub_request(:get, endpoint).to_return(status: 200, body: [row].to_json, headers: json_headers)

      experiments = service.list_experiments.experiments
      expect(experiments).to eq([row])
      expect(experiments.first[:kind]).to eq("shadow")
    end

    it "raises a 401 HttpError for the public key" do
      stub_request(:get, endpoint).to_return(status: 401, body: { error: "Invalid API key" }.to_json)

      expect { service.list_experiments }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
    end

    it "raises before any request without an API key" do
      Coolhand.configuration.api_key = nil

      expect { service.list_experiments }.to raise_error(Coolhand::Error, /API key is required/)
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end
  end

  describe "#get_experiment" do
    it "returns the detail view by hashid" do
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: detail.to_json)

      expect(service.get_experiment("e7x2mn4qk1zz")).to eq(detail)
    end

    it "returns each arm's live traffic with its nullable fields" do
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: detail.to_json)

      expect(service.get_experiment("e7x2mn4qk1zz")[:arms].first[:live]).to eq(live)
    end

    it "keeps null live fields as nil and zero exposures as 0" do
      empty = { as_of: live[:as_of], exposures: nil, first_exposure_at: nil, latest_exposure_at: nil, calls: 0,
                failures: 0, cost: { n: 0, total: nil, mean: nil, coverage: nil },
                latency_ms: { n: 0, total: nil, mean: nil, coverage: nil } }
      body = detail.merge(arms: [arms.first.merge(live: empty), arms.last.merge(live: live.merge(exposures: 0))])
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: body.to_json)

      first, second = service.get_experiment("e7x2mn4qk1zz")[:arms].map { |arm| arm[:live] }

      expect(first).to eq(empty)
      expect(first[:exposures]).to be_nil
      expect(first[:cost][:coverage]).to be_nil
      expect(second[:exposures]).to eq(0)
    end

    it "keeps live fields the SDK does not know" do
      extra = live.merge(p95_ms: 4100, cost: live[:cost].merge(currency: "USD"))
      body = detail.merge(arms: [arms.first.merge(live: extra)])
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: body.to_json)

      expect(service.get_experiment("e7x2mn4qk1zz")[:arms].first[:live]).to eq(extra)
    end

    it "returns the evaluation with each metric scored per arm" do
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200,
        body: detail.merge(result: evaluated, evaluated_at: "2026-12-09T14:02:31Z", verdict: "equivalent").to_json)

      result = service.get_experiment("e7x2mn4qk1zz")[:result]

      expect(result).to eq(evaluated)
      expect(result[:window]).to eq(from: "2026-12-04T14:02:30Z", to: "2026-12-09T14:02:31Z")
      expect(result[:metrics].keys)
        .to contain_exactly(:correctness_pass_rate, :feedback, :failures, :correctness_score, :cost, :latency)
      base = %i[n value delta z confidence p_winner note]
      result[:metrics].slice(:correctness_pass_rate, :feedback, :failures).each_value do |arms|
        expect(arms.values.map(&:keys)).to all(match_array(base + [:conversions]))
      end
      result[:metrics].slice(:correctness_score, :cost, :latency).each_value do |arms|
        expect(arms.values.map(&:keys)).to all(match_array(base + %i[mean stddev]))
      end
      expect(result.dig(:metrics, :correctness_pass_rate, :champion, :conversions)).to eq(352)
      expect(result.dig(:metrics, :cost, :challenger)).to include(mean: 0.0009, stddev: 0.0003, confidence: 0.99,
        p_winner: 1.0)
    end

    it "returns an empty result for an experiment not evaluated yet" do
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: detail.to_json)

      result = service.get_experiment("e7x2mn4qk1zz")[:result]

      expect(result).to eq({})
      expect(result.values_at(:window, :metrics)).to eq([nil, nil])
    end

    it "keeps fields the definition does not declare, at every level" do
      body = detail.merge(
        assessment: { opinion: "keep_running" },
        result: evaluated.merge(
          checks: [{ name: "sample_ratio", ok: true }],
          metrics: evaluated[:metrics].merge(
            cost: { champion: evaluated.dig(:metrics, :cost, :champion).merge(interval: [0.0041, 0.0043]) },
            agreement_rate: { challenger: { n: 12, value: 0.75 } }
          )
        )
      )
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: body.to_json)

      experiment = service.get_experiment("e7x2mn4qk1zz")

      expect(experiment).to eq(body)
      expect(experiment[:assessment]).to eq(opinion: "keep_running")
      expect(experiment.dig(:result, :checks)).to eq([{ name: "sample_ratio", ok: true }])
      expect(experiment.dig(:result, :metrics, :cost, :champion, :interval)).to eq([0.0041, 0.0043])
      expect(experiment.dig(:result, :metrics, :agreement_rate, :challenger, :value)).to eq(0.75)
    end

    it "does not reject enum values it does not know" do
      body = detail.merge(kind: "shadow", primary_metric: "agreement_rate", verdict: "promote")
      stub_request(:get, "#{endpoint}/e7x2mn4qk1zz").to_return(status: 200, body: body.to_json)

      experiment = service.get_experiment("e7x2mn4qk1zz")
      expect(experiment).to eq(body)
      expect(experiment[:kind]).to eq("shadow")
    end

    it "raises a 404 HttpError for an unknown or another client's id" do
      stub_request(:get, "#{endpoint}/nope").to_return(status: 404,
        body: { errors: { experiment: ["Couldn't locate the Experiment record"] } }.to_json)

      expect { service.get_experiment("nope") }.to raise_error(Coolhand::HttpError) { |e|
        expect(e.status).to eq(404)
        expect(JSON.parse(e.body)).to eq("errors" => { "experiment" => ["Couldn't locate the Experiment record"] })
      }
    end

    it "refuses a blank or dot id before any request" do
      ["", "  ", ".", "..", nil].each do |id|
        expect { service.get_experiment(id) }.to raise_error(Coolhand::Error, /get_experiment: id must be/)
      end
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end
  end

  describe "#get_experiment_by_key" do
    it "escapes each segment of the key and keeps the slashes" do
      stub = stub_request(:get, "#{endpoint}/by_key/TicketTriage%23call/x%3F").to_return(status: 200,
        body: detail.to_json)

      expect(service.get_experiment_by_key("TicketTriage#call/x?")).to eq(detail)
      expect(stub).to have_been_requested
    end

    it "refuses a key with an empty or dot segment before any request" do
      ["a/", "a//b", "a/../b", "./a", ""].each do |key|
        expect { service.get_experiment_by_key(key) }.to raise_error(Coolhand::Error, /get_experiment_by_key: key/)
      end
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end

    it "raises a 404 HttpError for an unknown key" do
      stub_request(:get, "#{endpoint}/by_key/unknown").to_return(status: 404, body: "{}")

      expect { service.get_experiment_by_key("unknown") }.to raise_error(Coolhand::HttpError) { |e|
        expect(e.status).to eq(404)
      }
    end
  end

  describe "#register_experiment" do
    it "posts the experiment with times as ISO 8601 UTC, leaving out what was not given" do
      stub = stub_request(:post, endpoint)
        .with(headers: { "X-API-Key" => "test-private-key", "Content-Type" => "application/json" })
        .to_return(status: 201, body: detail.to_json)
      arms = [{ key: "control", role: "champion", template_id: "t1" }, { key: "short", role: "challenger" }]

      result = service.register_experiment(key: "checkout-copy", name: "Shorter checkout copy", arms: arms,
        evaluate_at: Time.new(2026, 12, 21, 1, 0, 0, "+01:00"), primary_metric: "feedback",
        started_at: "2026-12-01T00:00:00Z")

      expect(result).to eq(detail)
      expect(stub.with do |request|
        JSON.parse(request.body) == {
          "experiment" => {
            "key" => "checkout-copy", "name" => "Shorter checkout copy", "primary_metric" => "feedback",
            "started_at" => "2026-12-01T00:00:00Z", "evaluate_at" => "2026-12-21T00:00:00Z",
            "arms" => [{ "key" => "control", "role" => "champion", "template_id" => "t1" },
                       { "key" => "short", "role" => "challenger" }]
          }
        }
      end).to have_been_requested
    end

    it "registers a shadow test with a comparator and no evaluation date" do
      stub = stub_request(:post, endpoint).to_return(status: 201, body: detail.to_json)
      arms = [{ key: "baseline", role: "champion", template_external_key: "Support#answer" },
              { key: "apprentice", role: "challenger" }]

      service.register_experiment(key: "support/haiku", name: "Haiku shadows Sonnet", arms: arms,
        traffic_mode: "shadow", comparator: { type: "fields", fields: ["label"] })

      expect(stub.with do |request|
        JSON.parse(request.body)["experiment"] == {
          "key" => "support/haiku", "name" => "Haiku shadows Sonnet", "traffic_mode" => "shadow",
          "comparator" => { "type" => "fields", "fields" => ["label"] },
          "arms" => [{ "key" => "baseline", "role" => "champion", "template_external_key" => "Support#answer" },
                     { "key" => "apprentice", "role" => "challenger" }]
        }
      end).to have_been_requested
    end

    it "raises a 422 HttpError carrying the field errors" do
      stub_request(:post, endpoint).to_return(status: 422,
        body: { errors: { arms: ["need exactly one champion"] } }.to_json)

      expect do
        service.register_experiment(key: "k", name: "n", evaluate_at: "2026-12-21T00:00:00Z", arms: [])
      end.to raise_error(Coolhand::HttpError) { |e|
        expect(e.status).to eq(422)
        expect(JSON.parse(e.body)).to eq("errors" => { "arms" => ["need exactly one champion"] })
      }
    end

    it "raises ArgumentError for a time it can't send, before any request" do
      expect do
        service.register_experiment(key: "k", name: "n", evaluate_at: 123, arms: [])
      end.to raise_error(ArgumentError, /evaluate_at/)
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end
  end

  describe "#update_experiment" do
    it "patches only the fields given" do
      stub = stub_request(:patch, "#{endpoint}/e7x2mn4qk1zz")
        .with(body: { experiment: { status: "cancelled" } }.to_json)
        .to_return(status: 200, body: detail.merge(status: "cancelled").to_json)

      expect(service.update_experiment("e7x2mn4qk1zz", status: "cancelled")).to include(status: "cancelled")
      expect(stub).to have_been_requested
    end

    it "sends evaluate_at as ISO 8601 UTC" do
      stub = stub_request(:patch, "#{endpoint}/e1")
        .with(body: { experiment: { name: "Renamed", evaluate_at: "2026-12-22T00:00:00Z" } }.to_json)
        .to_return(status: 200, body: detail.to_json)

      service.update_experiment("e1", name: "Renamed", evaluate_at: Time.utc(2026, 12, 22))

      expect(stub).to have_been_requested
    end

    it "raises a 422 HttpError for reopening an ended test" do
      stub_request(:patch, "#{endpoint}/e1").to_return(status: 422, body: { errors: { status: ["x"] } }.to_json)

      expect { service.update_experiment("e1", status: "concluded") }.to raise_error(Coolhand::HttpError) { |e|
        expect(e.status).to eq(422)
      }
    end

    it "refuses a blank id before any request" do
      expect { service.update_experiment(" ", name: "x") }.to raise_error(Coolhand::Error, /update_experiment/)
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end
  end

  describe "#experiment_status" do
    let(:key) { "TicketTriage#call/haiku_is_enough" }
    let(:status_url) { "#{endpoint}/by_key/TicketTriage%23call/haiku_is_enough" }
    let(:revision) do
      { fingerprint: "3f9a1c2b4d5e", status: "running", traffic_percent: 20.0,
        registered_at: "2026-12-01T00:00:00Z", ended_at: nil }
    end
    let(:status_body) do
      { key: key, status: "running", started_at: "2026-12-01T00:00:00Z", evaluate_at: "2026-12-08T00:00:00Z",
        ended_at: nil, revisions: [revision] }
    end
    let(:now) { [1000.0] }

    before { Coolhand.configuration.silent = false }

    # Only for the TTL examples: waiters measure their deadline on the real monotonic clock.
    def freeze_clock
      allow(Coolhand::ExperimentStatusCache).to receive(:monotonic_now) { now.first }
    end

    it "returns the ingest key's status body" do
      stub_request(:get, status_url).to_return(status: 200, body: status_body.to_json)

      expect(service.experiment_status(key)).to eq(status_body)
    end

    it "projects the private key's detail body onto the same fields" do
      stub_request(:get, status_url).to_return(status: 200,
        body: detail.merge(status_body).merge(revisions: [revision.merge(extra: 1)]).to_json)

      expect(service.experiment_status(key)).to eq(status_body)
    end

    it "waits at most 5 seconds for the answer" do
      stub_request(:get, status_url).to_return(status: 200, body: status_body.to_json)
      expect(service).to receive(:get_json).with(anything, "Experiment", timeout: 5).and_call_original

      service.experiment_status(key)
    end

    # Over a real socket: WebMock's stubs bypass Net::HTTP's own retry of an idempotent request.
    it "does not let Net::HTTP retry the read after a timeout, which would double the wait" do
      server = TCPServer.new("127.0.0.1", 0)
      connections = Queue.new
      acceptor = Thread.new { loop { connections << server.accept } }
      WebMock.allow_net_connect!
      Coolhand.configuration.base_url = "http://127.0.0.1:#{server.addr[1]}"
      stub_const("#{described_class}::STATUS_TIMEOUT", 0.2)

      expect { expect(service.experiment_status(key)).to be_nil }.to output(/failed/).to_stdout
      expect(connections.size).to eq(1)
    ensure
      WebMock.disable_net_connect!
      acceptor&.kill
      server&.close
    end

    it "is nil for an unknown key, without a warning" do
      stub_request(:get, status_url).to_return(status: 404, body: "{}")

      expect { expect(service.experiment_status(key)).to be_nil }.not_to output.to_stdout
    end

    it "is nil, with a warning, for a server error, a timeout or a body of the wrong shape" do
      stub_request(:get, status_url).to_return(status: 500, body: "boom")
      expect { expect(service.experiment_status(key)).to be_nil }.to output(/failed: .*500/).to_stdout

      Coolhand::ExperimentStatusCache.reset!
      stub_request(:get, status_url).to_timeout
      expect { expect(service.experiment_status(key)).to be_nil }.to output(/failed/).to_stdout

      Coolhand::ExperimentStatusCache.reset!
      stub_request(:get, status_url).to_return(status: 200, body: status_body.merge(status: "paused").to_json)
      expect { expect(service.experiment_status(key)).to be_nil }.to output(/unexpected response shape/).to_stdout
    end

    it "is nil, without a request, for a key that can't be put in the path" do
      expect { expect(service.experiment_status("a//b")).to be_nil }.to output(/empty or dot path segments/).to_stdout
      expect { expect(service.experiment_status(nil)).to be_nil }.to output(/experiment_status\(nil\)/).to_stdout
      expect(a_request(:any, /coolhandlabs/)).not_to have_been_made
    end

    it "never raises, even when the cache itself fails" do
      allow(Coolhand::ExperimentStatusCache).to receive(:fetch).and_raise(StandardError, "boom")

      expect(service.experiment_status(key)).to be_nil
    end

    it "caches an answer for 60 seconds" do
      freeze_clock
      stub = stub_request(:get, status_url).to_return(status: 200, body: status_body.to_json)

      service.experiment_status(key)
      now[0] += 59
      expect(Coolhand.experiment_service.experiment_status(key)).to eq(status_body)
      expect(stub).to have_been_requested.once

      now[0] += 2
      service.experiment_status(key)
      expect(stub).to have_been_requested.twice
    end

    it "caches a nil answer for 5 seconds" do
      freeze_clock
      stub = stub_request(:get, status_url).to_return(status: 404, body: "{}")

      service.experiment_status(key)
      now[0] += 4
      service.experiment_status(key)
      expect(stub).to have_been_requested.once

      now[0] += 2
      service.experiment_status(key)
      expect(stub).to have_been_requested.twice
    end

    it "does not share answers between API keys" do
      stub = stub_request(:get, status_url).to_return(status: 200, body: status_body.to_json)

      service.experiment_status(key)
      Coolhand.configuration.api_key = "another-key"
      service.experiment_status(key)

      expect(stub).to have_been_requested.twice
    end

    it "forgets the parent's answers in a forked child" do
      stub = stub_request(:get, status_url).to_return(status: 200, body: status_body.to_json)
      service.experiment_status(key)

      allow(Process).to receive(:pid).and_return(Process.pid + 1)
      service.experiment_status(key)

      expect(stub).to have_been_requested.twice
    end

    it "lets concurrent callers for one key share one request" do
      release = Queue.new
      stub = stub_request(:get, status_url).to_return do
        release.pop
        { status: 200, body: status_body.to_json }
      end

      threads = Array.new(3) { Thread.new { Coolhand.experiment_service.experiment_status(key) } }
      sleep 0.05 until threads.all? { |thread| thread.status == "sleep" }
      release << true

      expect(threads.map(&:value)).to all(eq(status_body))
      expect(stub).to have_been_requested.once
    end

    it "gives a waiter nil once its wait passes, and caches the owner's answer when it settles" do
      cache = Coolhand::ExperimentStatusCache
      release = Queue.new
      owner = Thread.new { cache.fetch(key, wait: 5) { release.pop } }
      sleep 0.01 until owner.status == "sleep"

      expect(cache.fetch(key, wait: 0.1) { raise "a waiter must not send its own request" }).to be_nil

      release << status_body
      expect(owner.value).to eq(status_body)
      expect(cache.fetch(key, wait: 0.1) { raise "the owner's answer should be cached" }).to eq(status_body)
    end
  end
end
