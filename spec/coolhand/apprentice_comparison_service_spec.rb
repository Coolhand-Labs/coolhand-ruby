# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

RSpec.describe Coolhand::ApprenticeComparisonService do
  let(:endpoint) { "https://coolhandlabs.com/api/v2/apprentice_comparisons" }
  let(:config) do
    instance_double(Coolhand::Configuration,
      api_key: "test-private-key",
      base_url: "https://coolhandlabs.com/api",
      silent: true,
      environment: "production",
      debug_mode: false)
  end
  let(:service) { described_class.new }
  let(:summary) do
    {
      answer_key: "ledger_item_id",
      window: { from: "2026-11-09T00:00:00Z", to: "2026-12-09T00:00:00Z" },
      calls: 12,
      calls_without_answer_key: 1,
      agreement_rate: 0.75,
      disagreements: 3,
      label_coverage: 0.6667,
      truncated: false,
      counts: { both_right: 9, apprentice_right: 1, champion_right: 1, unresolved_disagreement: 1 },
      comparison: {
        apprentice_right: 1, champion_right: 1, legacy_apprentice_right: 0, decisive: 2, min_decisive: 10,
        p_value: 1.0, verdict: "insufficient_data"
      },
      by_champion_answer: { answer: { calls: 11 }, none: { calls: 1 } },
      by_apprentice_confidence: { high: { calls: 12 } }
    }
  end
  let(:example_row) do
    {
      log_id: "xwjm0lgsdmy4",
      call_id: "receipt-match:1:uuid",
      created_at: "2026-12-01T10:00:00Z",
      category: "apprentice_right",
      agree: false,
      apprentice_answer: "lit_a",
      champion_answer: nil,
      apprentice_confidence: 0.99,
      human_answer: "lit_a",
      evidence: "structured",
      human_feedback_id: "k2mq8vnd5r1x"
    }
  end
  let(:page_headers) { { "X-Page" => "2", "X-Per-Page" => "5", "X-Total-Count" => "12", "X-Total-Pages" => "3" } }

  before do
    allow(Coolhand).to receive(:configuration).and_return(config)
  end

  def stub_comparison(body: { summary: summary, examples: [example_row] }, status: 200, headers: {}, query: nil)
    stub_request(:get, endpoint).with(query: query || hash_excluding({})).to_return(
      status: status,
      body: body.is_a?(String) ? body : JSON.generate(body),
      headers: { "Content-Type" => "application/json" }.merge(headers)
    )
  end

  describe "#initialize" do
    it "targets the apprentice_comparisons collection on the configured base_url" do
      expect(service.api_endpoint).to eq(endpoint)
    end

    it "is reachable from Coolhand.apprentice_comparison_service" do
      expect(Coolhand.apprentice_comparison_service).to be_a(described_class)
    end
  end

  describe "#get_apprentice_comparison" do
    it "GETs the endpoint with no query string by default, sending the private key and an Accept header" do
      stub_comparison(query: {})

      service.get_apprentice_comparison

      expect(WebMock).to have_requested(:get, endpoint)
        .with(headers: { "X-API-Key" => "test-private-key", "Accept" => "application/json" }, query: {})
    end

    it "maps every option to its wire name, sending the page size as `per`" do
      stub_comparison

      service.get_apprentice_comparison(
        workload_id: "abc123", since: "2026-11-01T00:00:00+02:00", until: Time.utc(2026, 12, 1),
        category: "unresolved_disagreement", answer_key: "ledger_item_id", page: 2, per: 50
      )

      expect(WebMock).to have_requested(:get, endpoint).with(query: {
        "workload_id" => "abc123",
        "since" => "2026-11-01T00:00:00+02:00",
        "until" => "2026-12-01T00:00:00Z",
        "category" => "unresolved_disagreement",
        "answer_key" => "ledger_item_id",
        "page" => "2",
        "per" => "50"
      })
    end

    it "percent-encodes a + offset so the server does not read it as a space" do
      stub_comparison

      service.get_apprentice_comparison(since: "2026-11-01T00:00:00+02:00")

      expect(WebMock).to have_requested(:get, endpoint).with(query: { "since" => "2026-11-01T00:00:00+02:00" })
    end

    it "omits options the caller did not set" do
      stub_comparison

      service.get_apprentice_comparison(category: "both_right")

      expect(WebMock).to have_requested(:get, endpoint).with(query: { "category" => "both_right" })
    end

    it "rejects a since that is not a Time, Date or String before any request" do
      expect { service.get_apprentice_comparison(since: 5) }.to raise_error(ArgumentError, /since must be/)
      expect(WebMock).not_to have_requested(:get, /apprentice_comparisons/)
    end

    it "types the summary, window, comparison and examples, keeping only the open-ended breakdowns as Hashes" do
      stub_comparison

      report = service.get_apprentice_comparison

      expect(report.summary).to be_a(Coolhand::ApprenticeComparisonSummary)
      expect(report.summary.window).to have_attributes(from: "2026-11-09T00:00:00Z", to: "2026-12-09T00:00:00Z")
      expect(report.summary.comparison).to be_a(Coolhand::ApprenticeComparisonResult)
      expect(report.summary.comparison).to have_attributes(decisive: 2, p_value: 1.0, verdict: "insufficient_data")
      expect(report.summary).to have_attributes(calls: 12, truncated: false, counts: summary[:counts])
      expect(report.summary.by_champion_answer).to eq(summary[:by_champion_answer])
      expect(report.summary.by_apprentice_confidence).to eq(summary[:by_apprentice_confidence])
      expect(report.examples.size).to eq(1)
      expect(report.examples.first).to be_a(Coolhand::ApprenticeComparisonExample)
      expect(report.examples.first).to have_attributes(example_row)
    end

    it "keeps nullable fields as nil" do
      nulled = summary.merge(answer_key: nil, agreement_rate: nil, label_coverage: nil)
      stub_comparison(body: { summary: nulled, examples: [example_row.merge(apprentice_answer: nil, evidence: nil)] })

      report = service.get_apprentice_comparison

      expect(report.summary).to have_attributes(answer_key: nil, agreement_rate: nil, label_coverage: nil)
      expect(report.examples.first).to have_attributes(champion_answer: nil, apprentice_answer: nil, evidence: nil)
    end

    it "ignores a field the server adds later" do
      stub_comparison(body: { summary: summary.merge(new_field: 1), examples: [example_row.merge(extra: true)] })

      expect(service.get_apprentice_comparison.examples.first.log_id).to eq("xwjm0lgsdmy4")
    end

    it "reads pagination of the examples from the response headers" do
      stub_comparison(headers: page_headers)

      pagination = service.get_apprentice_comparison(page: 2, per: 5).pagination

      expect(pagination).to have_attributes(
        current_page: 2, per_page: 5, total_count: 12, total_pages: 3, has_next_page: true, has_prev_page: true
      )
    end

    it "reads a window with no calls as a real zero, not an error" do
      empty = summary.merge(
        calls: 0, disagreements: 0, agreement_rate: nil, label_coverage: nil, answer_key: nil, counts: {},
        by_champion_answer: {}, by_apprentice_confidence: {}
      )
      stub_comparison(
        body: { summary: empty, examples: [] },
        headers: { "X-Page" => "1", "X-Per-Page" => "25", "X-Total-Count" => "0", "X-Total-Pages" => "0" }
      )

      report = service.get_apprentice_comparison

      expect(report.summary.calls).to eq(0)
      expect(report.examples).to eq([])
      expect(report.pagination).to have_attributes(total_count: 0, total_pages: 0, has_next_page: false)
    end

    it "raises an HttpError carrying 401 for a missing or public key" do
      stub_comparison(body: { error: "Invalid API key" }, status: 401)

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
    end

    it "raises an HttpError carrying 422 and the field errors for a bad category" do
      stub_comparison(body: { errors: { category: ["is not included in the list"] } }, status: 422)

      expect { service.get_apprentice_comparison(category: "bogus") }
        .to raise_error(Coolhand::HttpError, /is not included/) { |e|
          expect(e.status).to eq(422)
          expect(JSON.parse(e.body)["errors"]).to have_key("category")
        }
    end

    it "raises an HttpError carrying 504, never an empty result, when the comparison times out" do
      stub_comparison(body: { errors: { system: ["The comparison timed out. Shorten the window."] } }, status: 504)

      expect { service.get_apprentice_comparison }
        .to raise_error(Coolhand::HttpError, /timed out/) { |e|
          expect(e.status).to eq(504)
          expect(JSON.parse(e.body)["errors"]).to have_key("system")
        }
    end

    it "does not put the API key in a raised error" do
      stub_comparison(body: { error: "Invalid API key" }, status: 401)

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::HttpError) { |e|
        expect(e.message).not_to include("test-private-key")
      }
    end

    it "raises Coolhand::Error for a body that is not valid JSON" do
      stub_comparison(body: "<html>502 Bad Gateway</html>")

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /not valid JSON/)
    end

    it "raises Coolhand::Error for a body that is not a JSON object" do
      stub_comparison(body: [])

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /not a JSON object/)
    end

    it "raises Coolhand::Error when summary or examples is missing" do
      stub_comparison(body: { examples: [] })
      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /missing summary/)

      stub_comparison(body: { summary: summary })
      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /missing examples/)
    end

    it "raises Coolhand::Error naming a field the summary lacks" do
      stub_comparison(body: { summary: summary.except(:comparison), examples: [] })

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /summary is missing comparison/)
    end

    it "raises when no API key is configured, before any request" do
      allow(config).to receive(:api_key).and_return(nil)

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::Error, /API key is required/)
      expect(WebMock).not_to have_requested(:get, /apprentice_comparisons/)
    end

    it "does not follow a redirect, so the key is never replayed at another host" do
      stub_request(:get, endpoint).to_return(status: 302, headers: { "Location" => "https://evil.example/x" })

      expect { service.get_apprentice_comparison }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(302) }
      expect(WebMock).not_to have_requested(:get, "https://evil.example/x")
    end
  end
end
