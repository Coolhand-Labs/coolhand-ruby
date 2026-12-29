# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

RSpec.describe Coolhand::ExperimentEventService do
  let(:events_url) { "https://coolhandlabs.com/api/v2/experiment_events" }
  let(:posted) { [] }
  let(:service) { Coolhand.experiment_service }
  let(:key) { "TicketTriage#call/haiku_is_enough" }

  def registration(fingerprint = "3f9a1c2b4d5e")
    { type: "experiment.registered", experiment_key: key, name: "haiku_is_enough", fingerprint: fingerprint,
      hypothesis: { text: "Haiku is enough", lowers: ["cost"] },
      window: { starts_at: nil, ends_at: "2026-12-09T00:00:00Z" },
      traffic_percent: 20, challenger: { changed: ["model"] }, sent_at: "2026-12-02T00:00:00Z" }
  end

  def exposure(call_id = "call-1", **overrides)
    { type: "experiment.exposure", experiment_key: key, fingerprint: "3f9a1c2b4d5e", arm: "challenger",
      unit_bucket: 1742, traffic_percent: 20, call_id: call_id, occurred_at: "2026-12-02T00:00:01Z",
      facts: { squished: true } }.merge(overrides)
  end

  def ending
    { type: "experiment.ended", experiment_key: key, fingerprint: "3f9a1c2b4d5e", ended_at: "2026-12-09T00:00:00Z" }
  end

  def accept_all(request)
    events = JSON.parse(request.body).fetch("events")
    results = events.each_index.map { |i| { index: i, type: events[i]["type"], status: "accepted", errors: nil } }
    { status: 202, body: { results: results }.to_json, headers: { "Content-Type" => "application/json" } }
  end

  def posted_events
    posted.map { |body| body.fetch("events") }
  end

  # Holds the background worker so events queue up behind it; returns the release.
  def hold_worker
    release = Queue.new
    Coolhand::LogQueue.submit { release.pop }
    release
  end

  before do
    Coolhand.configure do |config|
      config.api_key = "test-ingest-key"
      config.silent = true
      config.enabled = false
    end
    stub_const("#{described_class}::RETRY_DELAY", 0)
    stub_request(:post, events_url).to_return do |request|
      posted << JSON.parse(request.body)
      accept_all(request)
    end
  end

  describe "the experiment service methods" do
    it "send each payload unchanged with the configured key" do
      expect(service.register(registration)).to be_nil
      expect(service.expose(exposure)).to be_nil
      expect(service.ended(ending)).to be_nil

      expect(a_request(:post,
        events_url).with(headers: { "X-API-Key" => "test-ingest-key" })).to have_been_made.times(3)
      expect(posted_events.flatten).to eq(JSON.parse([registration, exposure, ending].to_json))
    end

    it "accept String keys" do
      service.expose(JSON.parse(exposure.to_json))

      expect(posted_events.flatten.first["call_id"]).to eq("call-1")
    end

    it "drop an event whose type doesn't match the method, with a warning" do
      Coolhand.configuration.silent = false

      expect do
        service.register(exposure)
      end.to output(/expected type "experiment.registered", got "experiment.exposure"/)
        .to_stdout
      expect { service.expose("not a hash") }.to output(/got nil/).to_stdout
      expect(a_request(:post, events_url)).not_to have_been_made
    end

    it "drop an event that can't be serialized, with a warning, and send the rest" do
      Coolhand.configuration.silent = false

      expect { service.expose(exposure(facts: { latency_ms: Float::NAN })) }.to output(/Dropped an experiment.exposure/)
        .to_stdout
      service.expose(exposure("call-2"))

      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(["call-2"])
    end

    it "drop an event over the server's per-event size limit, with a warning" do
      Coolhand.configuration.silent = false
      stub_const("#{described_class}::MAX_EVENT_BYTES", 400)

      expect { service.expose(exposure(facts: { note: "x" * 400 })) }.to output(/larger than the server's 128KB/)
        .to_stdout
      expect(a_request(:post, events_url)).not_to have_been_made
    end

    it "never raise" do
      exploding = Class.new(Hash) { def [](*) = raise("boom") }.new

      expect(service.register(exploding)).to be_nil

      allow(Coolhand::LogQueue).to receive(:submit).and_raise(StandardError, "queue broke")
      expect(service.expose(exposure)).to be_nil
    end

    it "start a new drain after a failed submit" do
      allow(Coolhand::LogQueue).to receive(:submit).and_raise(StandardError, "queue broke")
      service.expose(exposure("call-1"))
      allow(Coolhand::LogQueue).to receive(:submit).and_call_original

      service.expose(exposure("call-2"))

      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-1 call-2])
    end
  end

  describe "batching" do
    before { Coolhand.configuration.async_logging = true }

    it "queues on the caller's thread and sends from the background" do
      release = hold_worker
      service.expose(exposure)
      expect(posted).to be_empty

      release << true
      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events).to eq([JSON.parse([exposure].to_json)])
    end

    it "sends events queued while the worker is busy together, in order" do
      release = hold_worker
      service.register(registration)
      service.expose(exposure("call-1"))
      service.ended(ending)
      release << true

      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.size).to eq(1)
      expect(posted_events.first.map { |event| event["type"] })
        .to eq(%w[experiment.registered experiment.exposure experiment.ended])
    end

    it "serializes each event when it is queued" do
      release = hold_worker
      payload = exposure
      service.expose(payload)
      payload[:arm] = "champion"
      release << true

      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.flatten.first["arm"]).to eq("challenger")
    end

    it "sends at most 500 events per request" do
      release = hold_worker
      1200.times { |i| service.expose(exposure("call-#{i}")) }
      release << true

      expect(Coolhand.flush(timeout: 5)).to be true
      expect(posted_events.map(&:size)).to eq([500, 500, 200])
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(Array.new(1200) { |i| "call-#{i}" })
    end

    it "sends one batch per job, so a log submitted during a long drain goes before its later batches" do
      sent = []
      stub_request(:post, events_url).to_return do |request|
        if sent.empty?
          # From another thread: a submit on the worker itself would run inline.
          Thread.new { Coolhand::LogQueue.submit { sent << :log } }.join
        end
        sent << :events
        accept_all(request)
      end
      release = hold_worker
      1200.times { |i| service.expose(exposure("call-#{i}")) }
      release << true

      expect(Coolhand.flush(timeout: 5)).to be true
      expect(sent).to eq(%i[events log events events])
    end

    it "holds registrations and endings past 50 per request for the next one, in order" do
      release = hold_worker
      40.times { |i| service.register(registration(format("%012x", i))) }
      5.times { |i| service.expose(exposure("call-#{i}")) }
      20.times { service.ended(ending) }
      release << true

      expect(Coolhand.flush(timeout: 2)).to be true
      first, second = posted_events
      expect(first.count { |event| event["type"] != "experiment.exposure" }).to eq(50)
      expect(first.count { |event| event["type"] == "experiment.exposure" }).to eq(5)
      expect(second.map { |event| event["type"] }).to eq(["experiment.ended"] * 10)
      expect(first.first(40).map { |event| event["fingerprint"] }).to eq(Array.new(40) { |i| format("%012x", i) })
    end

    it "keeps each request body under the size limit" do
      stub_const("#{described_class}::MAX_BATCH_BYTES", 1000)
      release = hold_worker
      20.times { |i| service.expose(exposure("call-#{i}")) }
      release << true

      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.size).to be > 1
      expect(posted.map { |body| body.to_json.bytesize }).to all(be <= 1000)
      expect(posted_events.flatten.size).to eq(20)
    end

    it "drops new events once the queue is full, warning once until it has drained" do
      Coolhand.configuration.silent = false
      stub_const("#{described_class}::MAX_QUEUED_EVENTS", 3)
      release = hold_worker

      expect { 5.times { |i| service.expose(exposure("call-#{i}")) } }
        .to output(/\A[^\n]*Experiment event queue is full \(3 events or \d+ bytes\)[^\n]*\n\z/).to_stdout
      release << true
      expect(Coolhand.flush(timeout: 2)).to be false
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-0 call-1 call-2])

      release = hold_worker
      expect { 4.times { |i| service.expose(exposure("again-#{i}")) } }.to output(/queue is full/).to_stdout
      release << true
      Coolhand.flush(timeout: 2)
    end

    it "drops new events once the queued events' bytes reach the limit, and counts only what is still queued" do
      Coolhand.configuration.silent = false
      stub_const("#{described_class}::MAX_QUEUED_BYTES", (JSON.generate(exposure("call-0")).bytesize * 2) + 10)
      release = hold_worker

      expect { 4.times { |i| service.expose(exposure("call-#{i}")) } }
        .to output(/\A[^\n]*Experiment event queue is full \(10000 events or \d+ bytes\)[^\n]*\n\z/).to_stdout
      release << true
      expect(Coolhand.flush(timeout: 2)).to be false
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-0 call-1])

      release = hold_worker
      2.times { |i| service.expose(exposure("again-#{i}")) }
      release << true
      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-0 call-1 again-0 again-1])
    end

    it "does not send the parent's queued events from a forked child" do
      release = hold_worker
      service.expose(exposure("parent"))

      allow(Process).to receive(:pid).and_return(Process.pid + 1)
      service.expose(exposure("child"))
      expect(Coolhand.flush(timeout: 2)).to be true
      release << true

      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(["child"])
    end

    it "starts a new drain when its queued job was discarded" do
      hold_worker
      service.expose(exposure("call-1"))
      Coolhand::LogQueue.reset!

      service.expose(exposure("call-2"))

      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-1 call-2])
    end

    it "sends events whose drain job was dropped from a full lane at the next flush" do
      stub_const("Coolhand::LogQueue::MAX_QUEUE_SIZE", 1)
      started = Queue.new
      release = Queue.new
      Coolhand::LogQueue.submit do
        started << true
        release.pop
      end
      started.pop
      service.expose(exposure("call-1"))
      Coolhand::LogQueue.submit { nil }
      release << true

      expect(Coolhand.flush(timeout: 2)).to be false
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-1])
    end
  end

  describe "inline sends (async logging off)" do
    it "register the exit flush, which sends any event an inline drain left behind" do
      allow(Coolhand::LogQueue).to receive(:register_at_exit)

      service.expose(exposure)

      expect(Coolhand::LogQueue).to have_received(:register_at_exit)
    end

    it "send only the events queued when the call started, leaving later ones for the next call or flush" do
      entered = Queue.new
      release = Queue.new
      stub_request(:post, events_url).to_return do |request|
        posted << JSON.parse(request.body)
        if posted.size == 1
          entered << true
          release.pop
        end
        accept_all(request)
      end
      first = Thread.new { service.expose(exposure("call-1")) }
      entered.pop

      service.expose(exposure("call-2"))
      release << true

      expect(first.join(2)).not_to be_nil
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-1])
      expect(Coolhand.flush(timeout: 2)).to be true
      expect(posted_events.flatten.map { |event| event["call_id"] }).to eq(%w[call-1 call-2])
    end
  end

  describe "delivery" do
    before { Coolhand.configuration.silent = false }

    it "retries a queued send once after a 5xx, a 429 or a network error" do
      Coolhand.configuration.async_logging = true
      [{ status: 503 }, { status: 429 }, Errno::ECONNRESET, Net::ReadTimeout, Net::OpenTimeout].each do |failure|
        WebMock.reset!
        stub = stub_request(:post, events_url)
        (failure.is_a?(Hash) ? stub.to_return(failure) : stub.to_raise(failure)).then.to_return { |r| accept_all(r) }

        expect do
          service.expose(exposure)
          expect(Coolhand.flush(timeout: 2)).to be true
        end.to output(/retrying/).to_stdout
        expect(a_request(:post, events_url)).to have_been_made.twice
      end
    end

    it "does not retry an inline send" do
      stub_request(:post, events_url).to_return(status: 503, body: "down")

      output = capture_stdout { service.expose(exposure) }

      expect(output).to match(/Dropped 1 experiment event\(s\): 503 - down/)
      expect(output).not_to match(/retrying/)
      expect(a_request(:post, events_url)).to have_been_made.once
    end

    it "drops the batch with an error after the retry also fails, and flush reports it" do
      Coolhand.configuration.async_logging = true
      stub_request(:post, events_url).to_return(status: 500, body: "down")

      expect do
        service.expose(exposure)
        expect(Coolhand.flush(timeout: 2)).to be false
      end.to output(/Dropped 1 experiment event\(s\): 500 - down/).to_stdout
      expect(a_request(:post, events_url)).to have_been_made.twice
    end

    it "drops the batch without retrying after an error that isn't a network error" do
      stub_request(:post, events_url).to_raise(ArgumentError.new("bad argument"))

      output = capture_stdout { service.expose(exposure) }

      expect(output).to match(/Dropped 1 experiment event\(s\): ArgumentError: bad argument/)
      expect(output).not_to match(/retrying/)
      expect(a_request(:post, events_url)).to have_been_made.once
    end

    it "does not retry any other 4xx" do
      stub_request(:post, events_url).to_return(status: 401, body: { error: "Invalid API key" }.to_json)

      expect { service.expose(exposure) }.to output(/Dropped 1 experiment event\(s\): 401 - .*Invalid API key/)
        .to_stdout
      expect(a_request(:post, events_url)).to have_been_made.once
    end

    it "logs each rejected event by type, key and call_id or fingerprint" do
      stub_request(:post, events_url).to_return(status: 202, body: {
        results: [
          { index: 0, type: "experiment.registered", status: "rejected", errors: { sent_at: ["is in the future"] } },
          { index: 1, type: "experiment.exposure", status: "accepted", errors: nil },
          { index: 2, type: "experiment.exposure", status: "rejected", errors: { unit_bucket: ["\e[31mbad"] } }
        ]
      }.to_json)
      Coolhand.configuration.async_logging = true
      release = hold_worker
      service.register(registration)
      service.expose(exposure("call-1"))
      service.expose(exposure("call-2"))

      output = capture_stdout do
        release << true
        Coolhand.flush(timeout: 2)
      end

      registered = %({"sent_at":["is in the future"]})
      exposed = %({"unit_bucket":["\\u001b[31mbad"]})
      expect(output.lines.grep(/rejected/)).to eq([
        %(⚠️ experiment.registered for "#{key}" (fingerprint 3f9a1c2b4d5e) was rejected: #{registered}\n),
        %(⚠️ experiment.exposure for "#{key}" (call_id call-2) was rejected: #{exposed}\n)
      ])
    end

    it "names a rejection by its index when the index is not one of the batch's events" do
      stub_request(:post, events_url).to_return(status: 202, body: {
        results: [{ index: -1, status: "rejected", errors: {} }, { index: 7, status: "rejected", errors: {} }]
      }.to_json)

      expect { service.expose(exposure) }
        .to output(/experiment event -1 was rejected: \{\}\n.*experiment event 7 was rejected/).to_stdout
    end

    it "tolerates a body without results" do
      stub_request(:post, events_url).to_return(status: 202, body: "")

      expect { service.expose(exposure) }.not_to output(/rejected|Dropped/).to_stdout
    end

    it "drops the batch without an API key, sending nothing" do
      Coolhand.configuration.api_key = nil

      expect { service.expose(exposure) }.to output(/Dropped 1 experiment event\(s\): an API key is required/).to_stdout
      expect(a_request(:post, events_url)).not_to have_been_made
    end

    it "prints the batch instead of sending it in debug mode" do
      Coolhand.configuration.debug_mode = true

      expect { service.expose(exposure) }.to output(/Debug Mode - Experiment events.*\n\{"events":\[\{"type"/)
        .to_stdout
      expect(a_request(:post, events_url)).not_to have_been_made
    end
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end
end
