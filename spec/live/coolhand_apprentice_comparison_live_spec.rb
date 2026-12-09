# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

# Read-only calls against a running Coolhand server; nothing here is mocked. Not part of the default run:
# set COOLHAND_SPEC_LIVE_BASE_URL (e.g. http://127.0.0.1:3000/api) and COOLHAND_SPEC_LIVE_API_KEY (a
# private key). Creates and mutates nothing. The figures in the response belong to the server's database,
# so the examples assert shape and invariants, not counts.
APPRENTICE_LIVE_URL = ENV.fetch("COOLHAND_SPEC_LIVE_BASE_URL", "").strip
APPRENTICE_LIVE_KEY = ENV.fetch("COOLHAND_SPEC_LIVE_API_KEY", "").strip

RSpec.describe Coolhand, if: !APPRENTICE_LIVE_URL.empty? && !APPRENTICE_LIVE_KEY.empty? do
  let(:categories) do
    %w[both_right apprentice_right champion_right both_wrong weak_negative unresolved_disagreement agreement_unlabelled]
  end
  let(:verdicts) { %w[insufficient_data no_difference apprentice_better champion_better] }
  let(:service) { Coolhand.apprentice_comparison_service }

  def configure(key)
    Coolhand.configure do |config|
      config.api_key = key
      config.base_url = APPRENTICE_LIVE_URL
      config.silent = true
      config.enabled = false
    end
  end

  before do
    WebMock.allow_net_connect!
    configure(APPRENTICE_LIVE_KEY)
  end

  after { WebMock.disable_net_connect! }

  it "returns typed summary, examples and pagination in the shape of the API definition" do
    report = service.get_apprentice_comparison

    summary = report.summary
    expect(summary.calls).to be_an(Integer)
    expect(summary.truncated).to be(true).or be(false)
    expect(summary.window.from).to be_a(String)
    expect(summary.counts.keys.map(&:to_s)).to all(satisfy { |key| categories.include?(key) })
    expect(summary.comparison.decisive).to eq(summary.comparison.apprentice_right + summary.comparison.champion_right)
    expect(summary.comparison.p_value).to be_a(Numeric)
    expect(verdicts).to include(summary.comparison.verdict)
    expect(summary.by_champion_answer).to be_a(Hash)
    expect(summary.by_apprentice_confidence).to be_a(Hash)
    expect(report.examples).to all(be_a(Coolhand::ApprenticeComparisonExample))
    expect(report.examples.map(&:category)).to all(satisfy { |category| categories.include?(category) })
    expect(report.pagination.total_count).to be >= report.examples.size
  end

  it "reads an empty window as a real zero, not an error" do
    report = service.get_apprentice_comparison(since: Time.utc(2020, 1, 1), until: Time.utc(2020, 1, 2))

    expect(report.summary.calls).to eq(0)
    expect(report.summary.comparison.verdict).to eq("insufficient_data")
    expect(report.examples).to eq([])
    expect(report.pagination.total_count).to eq(0)
  end

  it "filters examples by category without changing the summary, and honours per" do
    until_time = Time.now.utc
    all = service.get_apprentice_comparison(until: until_time, per: 1)
    only = service.get_apprentice_comparison(until: until_time, category: "apprentice_right", per: 1)

    expect(all.pagination.per_page).to eq(1)
    expect(only.summary.counts).to eq(all.summary.counts)
    expect(only.examples.map(&:category).uniq - ["apprentice_right"]).to be_empty
  end

  it "accepts a +hh:mm offset in a String window" do
    report = service.get_apprentice_comparison(since: "2026-11-01T00:00:00+02:00", until: "2026-12-01T00:00:00+02:00")

    expect(report.summary.calls).to be_an(Integer)
  end

  it "raises an HttpError carrying 422 for an unknown category" do
    expect { service.get_apprentice_comparison(category: "bogus") }
      .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(422) }
  end

  it "raises an HttpError carrying 422 for a window longer than 180 days" do
    expect { service.get_apprentice_comparison(since: Time.utc(2020, 1, 1), until: Time.utc(2020, 12, 31)) }
      .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(422) }
  end

  it "raises an HttpError carrying 401 for an invalid key" do
    configure("not-a-real-key")

    expect { Coolhand.apprentice_comparison_service.get_apprentice_comparison }
      .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(401) }
  end
end
