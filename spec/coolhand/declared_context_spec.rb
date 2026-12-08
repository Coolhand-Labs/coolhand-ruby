# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "net/http"

RSpec.describe Coolhand::DeclaredContext do
  describe ".with_context" do
    it "requires a block" do
      expect { Coolhand.with_context(reporter: "x") }.to raise_error(ArgumentError, /requires a block/)
    end

    it "is nil outside any block" do
      expect(described_class.current).to be_nil
    end

    it "exposes a frozen snapshot of the declared identity inside the block" do
      Coolhand.with_context(reporter: "squishling", workload: { key: "Parser#call", name: "Parser#call" },
        template: { "key" => "Parser#call/squish:L2" }) do
        expect(described_class.current).to eq(
          reporter: "squishling",
          workload: { key: "Parser#call", name: "Parser#call" },
          template: { key: "Parser#call/squish:L2" }
        )
        expect(described_class.current).to be_frozen
        expect(described_class.current[:workload]).to be_frozen
      end
    end

    it "drops fields the server does not accept and nil values" do
      Coolhand.with_context(workload: { key: "w", bogus: "x", description: nil }, template: { description: "no" }) do
        expect(described_class.current).to eq(workload: { key: "w" })
      end
    end

    it "does not let later mutation of the caller's hash change the snapshot" do
      workload = { key: "w" }
      Coolhand.with_context(workload: workload) do
        workload[:key] = "changed"
        expect(described_class.current[:workload]).to eq(key: "w")
      end
    end

    it "leaves no context when nothing is declared" do
      Coolhand.with_context { expect(described_class.current).to be_nil }
    end

    it "merges nested blocks per field, innermost winning" do
      Coolhand.with_context(reporter: "outer", workload: { key: "w" }) do
        Coolhand.with_context(template: { key: "t" }) do
          expect(described_class.current).to eq(reporter: "outer", workload: { key: "w" }, template: { key: "t" })
        end
        Coolhand.with_context(reporter: "inner") do
          expect(described_class.current[:reporter]).to eq("inner")
        end
        expect(described_class.current).to eq(reporter: "outer", workload: { key: "w" })
      end
    end

    it "replaces a workload wholesale instead of merging its keys" do
      Coolhand.with_context(workload: { id: "abc", key: "outer" }) do
        Coolhand.with_context(workload: { key: "inner" }) do
          expect(described_class.current[:workload]).to eq(key: "inner")
        end
      end
    end

    it "drops the inherited template when an inner block declares a different workload" do
      Coolhand.with_context(reporter: "outer", workload: { key: "a" }, template: { key: "a/t" }) do
        Coolhand.with_context(workload: { key: "b" }) do
          expect(described_class.current).to eq(reporter: "outer", workload: { key: "b" })
        end
        Coolhand.with_context(workload: { key: "b" }, template: { key: "b/t" }) do
          expect(described_class.current[:template]).to eq(key: "b/t")
        end
        expect(described_class.current[:template]).to eq(key: "a/t")
      end
    end

    it "restores the previous context after the block, even when it raises" do
      expect do
        Coolhand.with_context(reporter: "x") { raise "boom" }
      end.to raise_error("boom")
      expect(described_class.current).to be_nil
    end

    it "returns the block's value" do
      expect(Coolhand.with_context(reporter: "x") { :result }).to eq(:result)
    end

    it "rejects a non-Hash workload or template before running the block" do
      ran = false
      expect { Coolhand.with_context(workload: "Parser#call") { ran = true } }
        .to raise_error(ArgumentError, /workload must be a Hash/)
      expect { Coolhand.with_context(template: ["t"]) { ran = true } }
        .to raise_error(ArgumentError, /template must be a Hash/)
      expect(ran).to be false
      expect(described_class.current).to be_nil
    end

    it "rejects a workload or template with neither id nor key" do
      expect do
        Coolhand.with_context(workload: { name: "n" }) do
          nil
        end
      end.to raise_error(ArgumentError, /needs an :id or a :key/)
      expect do
        Coolhand.with_context(template: { name: "n" }) do
          nil
        end
      end.to raise_error(ArgumentError, /needs an :id or a :key/)
    end

    it "rejects keys the server would 422, before the block runs" do
      ["", " k", "k ", "/k", "k/", "a//b", "a\nb", "k" * 256].each do |key|
        expect { Coolhand.with_context(workload: { key: key }) { nil } }.to raise_error(ArgumentError, /key must be/)
      end
      Coolhand.with_context(workload: { key: "Parser#call/squish:L2 · x" }) { nil }
      Coolhand.with_context(workload: { key: "k" * 255 }) { nil }
    end

    it "rejects keys with a broken or non-UTF-8 encoding with ArgumentError" do
      ["\xff", "caf\xC3\xA9".b, "k".encode("UTF-16LE")].each do |key|
        expect { Coolhand.with_context(workload: { key: key }) { nil } }.to raise_error(ArgumentError, /key must be/)
      end
      expect(described_class.valid_key?("\xff")).to be false
    end

    it "rejects a template key with no workload, but allows an id or an enclosing workload" do
      expect { Coolhand.with_context(template: { key: "t" }) { nil } }.to raise_error(ArgumentError, /needs a workload/)
      Coolhand.with_context(template: { id: "abc" }) { nil }
      Coolhand.with_context(workload: { key: "w" }) do
        Coolhand.with_context(template: { key: "t" }) { expect(described_class.current[:template]).to eq(key: "t") }
      end
    end

    it "treats a blank id as not given and ignores keys that are not strings or symbols" do
      Coolhand.with_context(workload: { id: "  " }) { expect(described_class.current).to be_nil }
      Coolhand.with_context(workload: { id: "", key: "w", 1 => 2 }) do
        expect(described_class.current[:workload]).to eq(key: "w")
      end
    end

    it "does not leak into other threads" do
      seen = :unset
      Coolhand.with_context(reporter: "x") { Thread.new { seen = described_class.current }.join }
      expect(seen).to be_nil
    end

    describe "client_unique_id:" do
      before { Coolhand.configuration.silent = true }

      it "is a real keyword, so callers can feature-detect it" do
        expect(Coolhand.method(:with_context).parameters).to include(%i[key client_unique_id])
      end

      it "is exposed as a frozen copy inside the block" do
        id = +"abc.1"
        Coolhand.with_context(client_unique_id: id) do
          id << "x"
          expect(described_class.current).to eq(client_unique_id: "abc.1")
          expect(described_class.current[:client_unique_id]).to be_frozen
        end
      end

      it "nests with the innermost block winning, and an unset inner block inheriting" do
        Coolhand.with_context(client_unique_id: "outer", workload: { key: "w" }) do
          Coolhand.with_context(template: { key: "t" }) do
            expect(described_class.current[:client_unique_id]).to eq("outer")
          end
          Coolhand.with_context(client_unique_id: "inner") do
            expect(described_class.current[:client_unique_id]).to eq("inner")
          end
          expect(described_class.current[:client_unique_id]).to eq("outer")
        end
        expect(described_class.current).to be_nil
      end

      it "is restored after the block raises" do
        expect { Coolhand.with_context(client_unique_id: "x") { raise "boom" } }.to raise_error("boom")
        expect(described_class.current).to be_nil
      end

      it "accepts exactly 255 characters" do
        id = "a" * 255
        Coolhand.with_context(client_unique_id: id) { expect(described_class.current[:client_unique_id]).to eq(id) }
      end

      [nil, "", "   ", "a" * 256, "a\nb", "a\u0000b", "a\u200Bb", 42, :sym, ["a"], (+"\xFF").force_encoding("UTF-8")]
        .each do |bad|
        it "drops #{bad.inspect[0, 20]} and still runs the block" do
          ran = false
          Coolhand.with_context(client_unique_id: bad) do
            ran = true
            expect(described_class.current).to be_nil
          end
          expect(ran).to be true
        end
      end

      it "keeps the outer id when an inner one is invalid" do
        Coolhand.with_context(client_unique_id: "outer") do
          Coolhand.with_context(client_unique_id: "") do
            expect(described_class.current[:client_unique_id]).to eq("outer")
          end
        end
      end
    end

    it "is cleared by reset_configuration!" do
      Thread.current[described_class::THREAD_KEY] = { reporter: "x" }
      Coolhand.reset_configuration!
      expect(described_class.current).to be_nil
    end
  end

  describe "captured Net::HTTP calls" do
    let(:coolhand_url) { "https://coolhandlabs.com/api/v2/llm_request_logs" }
    let(:posted) { [] }

    before do
      Coolhand.configure do |c|
        c.api_key = "test-key"
        c.silent = true
        c.intercept_addresses = ["api.test.com"]
      end
      stub_request(:get, "https://api.test.com/hello").to_return(status: 200, body: '{"msg":"hi"}')
      stub_request(:post, coolhand_url).to_return do |request|
        posted << JSON.parse(request.body)
        { status: 200, body: "{}", headers: { "Content-Type" => "application/json" } }
      end
    end

    def call_llm
      uri = URI("https://api.test.com/hello")
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.request(Net::HTTP::Get.new(uri))
    end

    it "sends declared next to raw_request and collector" do
      Coolhand.with_context(reporter: "squishling", workload: { key: "Parser#call" }, template: { key: "t1" }) do
        call_llm
      end

      log = posted.fetch(0).fetch("llm_request_log")
      expect(log).to include("raw_request", "collector")
      expect(log["declared"]).to eq(
        "reporter" => "squishling",
        "workload" => { "key" => "Parser#call" },
        "template" => { "key" => "t1" }
      )
    end

    it "omits declared outside a context" do
      call_llm

      expect(posted.fetch(0).fetch("llm_request_log")).not_to have_key("declared")
    end

    it "keeps the snapshot when logs are sent from the background queue" do
      Coolhand.configuration.async_logging = true

      Coolhand.with_context(workload: { key: "Parser#call" }) { call_llm }
      Coolhand.with_context(workload: { key: "Other#call" }) { call_llm }
      expect(Coolhand.flush(timeout: 2)).to be true

      expect(posted.map { |p| p.dig("llm_request_log", "declared", "workload", "key") })
        .to contain_exactly("Parser#call", "Other#call")
    end

    it "sends client_unique_id on the log, outside declared" do
      Coolhand.with_context(client_unique_id: "abc.1", workload: { key: "Parser#call" }) { call_llm }

      log = posted.fetch(0).fetch("llm_request_log")
      expect(log["client_unique_id"]).to eq("abc.1")
      expect(log["declared"]).to eq("workload" => { "key" => "Parser#call" })
    end

    it "omits declared when only a client_unique_id is set" do
      Coolhand.with_context(client_unique_id: "abc.1") { call_llm }

      log = posted.fetch(0).fetch("llm_request_log")
      expect(log["client_unique_id"]).to eq("abc.1")
      expect(log).not_to have_key("declared")
    end

    it "omits client_unique_id outside a context or when it was invalid" do
      call_llm
      Coolhand.with_context(client_unique_id: "") { call_llm }

      posted.each { |p| expect(p.fetch("llm_request_log")).not_to have_key("client_unique_id") }
    end

    it "keeps the client_unique_id when logs are sent from the background queue" do
      Coolhand.configuration.async_logging = true

      Coolhand.with_context(client_unique_id: "abc.1") { call_llm }
      Coolhand.with_context(client_unique_id: "abc.2") { call_llm }
      expect(Coolhand.flush(timeout: 2)).to be true

      expect(posted.map { |p| p.dig("llm_request_log", "client_unique_id") }).to contain_exactly("abc.1", "abc.2")
    end

    it "sends the experiment tag in declared, even with no workload or template" do
      Coolhand.with_context(experiment_key: "TicketTriage#call/haiku", arm: "challenger",
        fingerprint: "3f9a1c2b4d5e") do
        call_llm
      end

      expect(posted.fetch(0).dig("llm_request_log", "declared")).to eq(
        "experiment" => { "key" => "TicketTriage#call/haiku", "arm" => "challenger", "fingerprint" => "3f9a1c2b4d5e" }
      )
    end

    it "sends a shadow test's pair_id in the experiment tag" do
      Coolhand.with_context(experiment_key: "support/haiku", arm: "apprentice", pair_id: "ticket-42") { call_llm }

      expect(posted.fetch(0).dig("llm_request_log", "declared", "experiment"))
        .to eq("key" => "support/haiku", "arm" => "apprentice", "pair_id" => "ticket-42")
    end

    it "keeps the experiment tag when logs are sent from the background queue" do
      Coolhand.configuration.async_logging = true

      Coolhand.with_context(workload: { key: "Parser#call" }, experiment_key: "exp", arm: "champion") { call_llm }
      Coolhand.with_context(experiment_key: "exp", arm: "challenger") { call_llm }
      expect(Coolhand.flush(timeout: 2)).to be true

      expect(posted.map { |p| p.dig("llm_request_log", "declared", "experiment") })
        .to contain_exactly({ "key" => "exp", "arm" => "champion" }, { "key" => "exp", "arm" => "challenger" })
    end

    it "logs warnings the server returns for an ignored declaration" do
      Coolhand.configuration.silent = false
      stub_request(:post, coolhand_url).to_return(
        status: 200, body: { warnings: ["Declared workload/template was ignored: over cap"] }.to_json
      )

      expect { Coolhand.with_context(workload: { key: "w" }) { call_llm } }
        .to output(%r{Declared workload/template was ignored: over cap}).to_stdout
    end
  end

  describe "experiment tags" do
    let(:tag) do
      { experiment_key: "TicketTriage#call/haiku_is_enough", arm: "challenger", fingerprint: "3f9a1c2b4d5e" }
    end

    before do
      described_class.instance_variable_set(:@warned_invalid_experiment, false)
      Coolhand.configuration.silent = false
    end

    def declared_experiment(**context)
      Coolhand.with_context(**context) { described_class.current&.fetch(:experiment, nil) }
    end

    it "takes experiment_key:, arm: and fingerprint: as keywords, the names Squishling detects" do
      parameters = Coolhand.method(:with_context).parameters

      expect(parameters).to include(%i[key experiment_key], %i[key arm], %i[key fingerprint])
    end

    it "declares the tag as a frozen unit" do
      experiment = declared_experiment(**tag)

      expect(experiment).to eq(key: tag[:experiment_key], arm: "challenger", fingerprint: "3f9a1c2b4d5e")
      expect(experiment).to be_frozen
    end

    it "takes pair_id: as a keyword" do
      expect(Coolhand.method(:with_context).parameters).to include(%i[key pair_id])
    end

    it "adds a pair_id to the tag, with or without a fingerprint" do
      expect(declared_experiment(**tag, pair_id: "ticket-42:try.1"))
        .to eq(key: tag[:experiment_key], arm: "challenger", fingerprint: "3f9a1c2b4d5e", pair_id: "ticket-42:try.1")
      expect(declared_experiment(experiment_key: "exp", arm: "apprentice", pair_id: "p" * 255))
        .to eq(key: "exp", arm: "apprentice", pair_id: "p" * 255)
      expect(declared_experiment(experiment_key: "exp", arm: "a", pair_id: "ticket-42")[:pair_id]).to be_frozen
      expect(declared_experiment(experiment_key: "exp", arm: "a", pair_id: 42)[:pair_id]).to eq("42")
    end

    it "treats a nil fingerprint as not given" do
      expect(declared_experiment(experiment_key: "exp", arm: "a", fingerprint: nil)).to eq(key: "exp", arm: "a")
    end

    it "accepts every character the server allows, and the longest key and arm" do
      expect(declared_experiment(experiment_key: "A0_.:#/?!-z", arm: "9b-c")).to eq(key: "A0_.:#/?!-z", arm: "9b-c")
      expect(declared_experiment(experiment_key: "k" * 255, arm: "a" * 100, fingerprint: "f" * 64))
        .to eq(key: "k" * 255, arm: "a" * 100, fingerprint: "f" * 64)
    end

    {
      "a key without an arm" => { experiment_key: "exp" },
      "an arm without a key" => { arm: "challenger" },
      "only a fingerprint" => { fingerprint: "abc" },
      "a key over 255 characters" => { experiment_key: "k" * 256, arm: "a" },
      "an arm over 100 characters" => { experiment_key: "exp", arm: "a" * 101 },
      "a key starting with a symbol" => { experiment_key: "-exp", arm: "a" },
      "a key with a space" => { experiment_key: "my exp", arm: "a" },
      "a non-ASCII key" => { experiment_key: "expé", arm: "a" },
      "a key that isn't a String" => { experiment_key: :exp, arm: "a" },
      "an uppercase fingerprint" => { experiment_key: "exp", arm: "a", fingerprint: "ABC" },
      "a fingerprint over 64 characters" => { experiment_key: "exp", arm: "a", fingerprint: "f" * 65 },
      "an empty fingerprint" => { experiment_key: "exp", arm: "a", fingerprint: "" },
      "only a pair_id" => { pair_id: "ticket-42" },
      "a pair_id over 255 characters" => { experiment_key: "exp", arm: "a", pair_id: "p" * 256 },
      "a pair_id with a space" => { experiment_key: "exp", arm: "a", pair_id: "ticket 42" },
      "a pair_id starting with a symbol" => { experiment_key: "exp", arm: "a", pair_id: "#42" },
      "an empty pair_id" => { experiment_key: "exp", arm: "a", pair_id: "" },
      "a negative Integer pair_id" => { experiment_key: "exp", arm: "a", pair_id: -1 },
      "an Integer pair_id over 255 digits" => { experiment_key: "exp", arm: "a", pair_id: 10**255 },
      "a pair_id that isn't a String or an Integer" => { experiment_key: "exp", arm: "a", pair_id: :ticket }
    }.each do |description, context|
      it "drops the whole tag for #{description}, without raising" do
        expect { expect(declared_experiment(**context)).to be_nil }.to output(/Ignoring experiment tag/).to_stdout
      end
    end

    it "warns about an invalid tag once per process" do
      expect do
        3.times { declared_experiment(experiment_key: "exp") }
      end.to output(/\A[^\n]*Ignoring experiment tag[^\n]*\n\z/).to_stdout
    end

    it "still runs the block, with the rest of the declaration, when the tag is invalid" do
      Coolhand.configuration.silent = true

      Coolhand.with_context(workload: { key: "w" }, experiment_key: "exp") do
        expect(described_class.current).to eq(workload: { key: "w" })
      end
    end

    it "is replaced as a whole by an inner block that sets only a pair_id, which alone is invalid" do
      Coolhand.configuration.silent = true

      Coolhand.with_context(**tag) do
        expect(declared_experiment(pair_id: "ticket-42")).to be_nil
      end
    end

    it "is inherited by an inner block that sets none of the four, even one declaring a new workload" do
      Coolhand.with_context(**tag) do
        Coolhand.with_context(workload: { key: "other" }, template: { key: "other/t" }) do
          expect(described_class.current[:experiment]).to include(arm: "challenger")
        end
        expect(declared_experiment(experiment_key: nil, arm: nil, fingerprint: nil)).to include(arm: "challenger")
      end
    end

    it "is replaced as a whole by an inner block that sets one" do
      Coolhand.with_context(**tag) do
        expect(declared_experiment(experiment_key: "other", arm: "champion")).to eq(key: "other", arm: "champion")
        expect(described_class.current[:experiment][:fingerprint]).to eq("3f9a1c2b4d5e")
      end
    end

    it "is cleared by an inner block with an invalid tag, so its calls don't count toward the outer arm" do
      Coolhand.configuration.silent = true

      Coolhand.with_context(workload: { key: "w" }, **tag) do
        Coolhand.with_context(experiment_key: tag[:experiment_key], arm: "bad arm") do
          expect(described_class.current).to eq(workload: { key: "w" })
        end
        expect(described_class.current[:experiment]).to include(arm: "challenger")
      end
    end

    it "is snapshotted with the rest of the context, so another thread does not see it" do
      Coolhand.with_context(**tag) do
        expect(Thread.new { described_class.current }.value).to be_nil
      end
    end
  end
end
