# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "securerandom"

# The experiments API against a running Coolhand server; nothing here is mocked. Not part of the default
# run: set COOLHAND_SPEC_LIVE_BASE_URL (e.g. http://127.0.0.1:3000/api) and COOLHAND_SPEC_LIVE_INGEST_KEY
# (a public key: the experiment service, the status read and experiment tags) and/or
# COOLHAND_SPEC_LIVE_API_KEY (a private key: list, show, register, update). Every experiment it reports or
# registers uses a fresh key.
LIVE_EXPERIMENTS_URL = ENV.fetch("COOLHAND_SPEC_LIVE_BASE_URL", "").strip
LIVE_INGEST_KEY = ENV.fetch("COOLHAND_SPEC_LIVE_INGEST_KEY", "").strip
LIVE_PRIVATE_KEY = ENV.fetch("COOLHAND_SPEC_LIVE_API_KEY", "").strip

RSpec.describe Coolhand, if: !LIVE_EXPERIMENTS_URL.empty? do
  def configure(key)
    Coolhand.configure do |config|
      config.api_key = key
      config.base_url = LIVE_EXPERIMENTS_URL
      config.silent = false
      config.enabled = false
    end
  end

  def fresh_key
    "RubyLive#call/run_#{Time.now.to_i}_#{SecureRandom.hex(3)}"
  end

  def registration(key, fingerprint)
    { type: "experiment.registered", experiment_key: key, name: "ruby live", fingerprint: fingerprint,
      hypothesis: { text: "The challenger is as good for less", lowers: ["cost"], holds: ["correctness"] },
      window: { starts_at: nil, ends_at: (Time.now.utc + (7 * 86_400)).iso8601 }, unit: { kind: "call" },
      traffic_percent: 20, challenger: { changed: ["model"], settings: { model: "claude-haiku-4-5" } },
      squishling_version: "0.0.0-live", sent_at: Time.now.utc.iso8601 }
  end

  def exposure(key, fingerprint, **overrides)
    { type: "experiment.exposure", experiment_key: key, fingerprint: fingerprint, arm: "challenger",
      unit_bucket: 1742, traffic_percent: 20, call_id: "call-#{SecureRandom.hex(6)}",
      occurred_at: Time.now.utc.iso8601, facts: { squished: true, latency_ms: 812 } }.merge(overrides)
  end

  def output_of
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  # Sends what the block queued and returns what the gem printed meanwhile.
  def flushed_output
    output_of do
      yield
      expect(Coolhand.flush(timeout: 15)).to be true
    end
  end

  let(:service) { Coolhand.experiment_service }

  before do
    WebMock.allow_net_connect!
    Coolhand.configuration.async_logging = true
  end

  after { WebMock.disable_net_connect! }

  context "with the ingest key", if: !LIVE_INGEST_KEY.empty? do
    let(:key) { fresh_key }
    let(:fingerprint) { SecureRandom.hex(6) }

    before { configure(LIVE_INGEST_KEY) }

    it "registers an experiment through the experiment service and reads its status back by key" do
      output = flushed_output do
        service.register(registration(key, fingerprint))
        service.expose(exposure(key, fingerprint))
        service.expose(exposure(key, fingerprint, arm: "champion", unit_bucket: 9000))
      end

      expect(output).not_to match(/rejected|Dropped/)
      status = service.experiment_status(key)
      expect(status.keys).to contain_exactly(:key, :status, :started_at, :evaluate_at, :ended_at, :revisions)
      expect(status).to include(key: key, status: "running", ended_at: nil)
      expect(status.values_at(:started_at, :evaluate_at)).to all(be_a(String))
      expect(status[:revisions]).to match([
        { fingerprint: fingerprint, status: "running", traffic_percent: 20, registered_at: a_kind_of(String),
          ended_at: nil }
      ])
    end

    it "is safe to resend: a repeated exposure and registration are not rejected" do
      once = exposure(key, fingerprint)
      output = flushed_output do
        service.register(registration(key, fingerprint))
        service.expose(once)
      end
      output += flushed_output do
        service.expose(once)
        service.register(registration(key, fingerprint))
      end

      expect(output).not_to match(/rejected|Dropped/)
    end

    it "records an ending against the fingerprint" do
      ended_at = Time.now.utc.iso8601
      flushed_output do
        service.register(registration(key, fingerprint))
        service.ended(type: "experiment.ended", experiment_key: key, fingerprint: fingerprint, ended_at: ended_at,
          noticed_at: ended_at)
      end

      revisions = service.experiment_status(key)[:revisions]
      expect(revisions.size).to eq(1)
      expect(revisions.first[:ended_at]).to be_a(String)
    end

    it "logs a rejected event by type, key and call_id without failing the rest of the batch" do
      bad = exposure(key, fingerprint, unit_bucket: 20_000)
      output = flushed_output do
        service.register(registration(key, fingerprint))
        service.expose(bad)
      end

      expect(output.lines.grep(/rejected/)).to match([
        a_string_matching(
          /experiment\.exposure for "#{Regexp.escape(key)}" \(call_id #{bad[:call_id]}\) was rejected: .*unit_bucket/
        )
      ])
      expect(service.experiment_status(key)).to include(key: key)
    end

    it "returns nil from experiment_status for an unknown key" do
      expect(service.experiment_status(fresh_key)).to be_nil
    end

    it "refuses the private-key reads to the ingest key with a 401" do
      expect { service.list_experiments }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
    end

    it "stores the experiment tag of a captured call, with no workload or template declared" do
      sent = []
      allow(Coolhand::ApiService).to receive(:new).and_wrap_original do |new, *args|
        new.call(*args).tap do |api|
          allow(api).to(receive(:send_llm_request_log).and_wrap_original do |send, *a|
            send.call(*a).tap do |r|
              sent << r
            end
          end)
        end
      end
      up = URI("#{LIVE_EXPERIMENTS_URL.delete_suffix('/api')}/up")
      output_of do
        Coolhand.configure do |config|
          config.intercept_addresses = ["#{up.host}:#{up.port}/up"]
          config.enabled = true
        end
      end

      output = flushed_output do
        Coolhand.with_context(experiment_key: key, arm: "challenger", fingerprint: fingerprint) do
          Net::HTTP.get_response(up)
        end
      end

      expect(output).not_to match(/Coolhand: Declared/)
      expect(sent.size).to eq(1)
      expect(sent.first[:warnings]).to eq([])
      expect(sent.first.dig(:metadata, :coolhand_declared))
        .to eq(experiment_key: key, arm: "challenger", fingerprint: fingerprint)
    end
  end

  context "with an invalid key" do
    before { configure("ch_pub_definitely_not_a_real_key") }

    it "drops a batch the server refuses with 401, logging it instead of raising, and flush reports it" do
      output = output_of do
        expect(service.expose(exposure(fresh_key, "abc123"))).to be_nil
        expect(Coolhand.flush(timeout: 15)).to be false
      end

      expect(output).to match(/Dropped 1 experiment event\(s\): 401/)
    end

    it "refuses the private-key reads to an invalid key with a 401" do
      expect { service.list_experiments }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
      expect { service.get_experiment("anything") }
        .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
    end

    it "returns nil from experiment_status, with a warning" do
      output = output_of { expect(service.experiment_status("anything")).to be_nil }

      expect(output).to match(/experiment_status\("anything"\) failed: .*401/)
    end
  end

  context "with the private key", if: !LIVE_PRIVATE_KEY.empty? do
    def register_live_experiment(key)
      service.register_experiment(key: key, name: "ruby live #{key}", evaluate_at: Time.now + (7 * 86_400),
        arms: [{ key: "control", role: "champion" }, { key: "variant", role: "challenger" }])
    end

    before { configure(LIVE_PRIVATE_KEY) }

    it "lists experiments with pagination from the headers" do
      result = service.list_experiments(per: 2)

      expect(result.experiments.size).to be <= 2
      expect(result.pagination.per_page).to eq(2)
    end

    it "searches the list with q, and leaves live off the listed arms" do
      summary = service.list_experiments(per: 1).experiments.first
      skip "The live client has no experiments to read; this test does not create one." unless summary

      found = service.list_experiments(q: summary[:key].upcase).experiments
      expect(found.map { |row| row[:id] }).to include(summary[:id])
      expect(found.flat_map { |row| row[:arms] }).to all(satisfy { |arm| !arm.key?(:live) })
      expect(service.list_experiments(q: "no-such-experiment-#{SecureRandom.hex(6)}").experiments).to eq([])
    end

    it "returns each arm's live traffic on the detail view, by id and by key" do
      summary = service.list_experiments(per: 1).experiments.first
      skip "The live client has no experiments to read; this test does not create one." unless summary

      [service.get_experiment(summary[:id]), service.get_experiment_by_key(summary[:key])].each do |detail|
        expect(detail[:arms]).not_to be_empty
        detail[:arms].each do |arm|
          live = arm[:live]
          expect(live[:as_of]).to be_a(String)
          expect(live[:exposures]).to be_nil.or be_an(Integer)
          expect(live[:calls]).to be_an(Integer)
          expect(live[:failures]).to be_an(Integer)
          [live[:cost], live[:latency_ms]].each do |stat|
            expect(stat[:n]).to be_an(Integer)
            expect([stat[:total], stat[:mean], stat[:coverage]]).to all(be_nil.or(be_a(Numeric)))
          end
        end
      end
    end

    it "filters logs by experiment_key and experiment_arm" do
      logs = Coolhand.log_service
      unknown = fresh_key

      expect(logs.search_logs(experiment_key: unknown).logs).to eq([])
      expect(logs.search_logs(experiment_key: unknown, experiment_arm: "challenger").logs).to eq([])
      expect(logs.search_logs(experiment_arm: "no-such-arm-#{SecureRandom.hex(6)}").logs).to eq([])
    end

    it "gets an experiment exactly as the server sends it, fields the gem does not document included" do
      key = fresh_key
      registered = register_live_experiment(key)
      id = registered[:id]

      detail = service.get_experiment(id)
      raw = Net::HTTP.get_response(URI("#{service.api_endpoint}/#{id}"), "X-API-Key" => LIVE_PRIVATE_KEY)

      expect(raw.code).to eq("200")
      expect(detail).to eq(JSON.parse(raw.body, symbolize_names: true))
      expect(detail).to include(id: id, key: key, arms: registered[:arms])
      expect(detail[:result]).to be_a(Hash)
      expect(detail[:revisions]).to be_an(Array)
    ensure
      service.update_experiment(id, status: "cancelled") if id
    end

    it "raises a 404 HttpError for an unknown experiment id" do
      expect { service.get_experiment("nosuchexperiment") }
        .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(404) }
    end

    it "rejects an unknown status filter with 422" do
      expect { service.list_experiments(status: "paused") }
        .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(422) }
    end

    it "registers, reads by id and key, and cancels an experiment" do
      key = fresh_key
      registered = register_live_experiment(key)

      expect(registered).to include(key: key, origin: "api", status: "running")
      id = registered[:id]
      expect(service.get_experiment(id)).to include(id: id, key: key)
      expect(service.get_experiment_by_key(key)).to include(id: id)
      expect(service.update_experiment(id, status: "cancelled")).to include(status: "cancelled")
      expect { service.update_experiment(id, status: "concluded") }
        .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(422) }
    end
  end
end
