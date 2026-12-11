# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

# Read-only calls against a running Coolhand server. Not part of the default run: set
#   COOLHAND_SPEC_LIVE_BASE_URL=http://127.0.0.1:3000/api
# to exercise it. Sends no key unless COOLHAND_SPEC_LIVE_API_KEY is set. Makes five requests (the list is
# fetched once per example), so against a server enforcing the 1-per-minute anonymous limit, run it with a
# private key or expect a 429. Creates and mutates nothing.
MODEL_CATALOG_LIVE = !ENV.fetch("COOLHAND_SPEC_LIVE_BASE_URL", "").strip.empty?

RSpec.describe Coolhand, if: MODEL_CATALOG_LIVE do
  let(:service) { Coolhand.model_catalog_service }
  let(:private_key) { ENV.fetch("COOLHAND_SPEC_LIVE_API_KEY", "").strip }

  before do
    WebMock.allow_net_connect!
    Coolhand.configure do |config|
      config.base_url = ENV.fetch("COOLHAND_SPEC_LIVE_BASE_URL")
      config.api_key = private_key unless private_key.empty?
      config.silent = true
      config.enabled = false
    end
  end

  after { WebMock.disable_net_connect! }

  it "lists models, each with the slug get_model takes, then fetches one by that slug" do
    models = service.search_models
    row = models.first

    expect(models).not_to be_empty
    expect(row).to include(:slug, :source_api, :provider)
    expect(models.map { |m| m[:slug] }).to all(be_a(String).and(satisfy { |slug| !slug.empty? }))
    expect(service.get_model(row[:slug])).to include(slug: row[:slug])
  end

  it "filters by provider" do
    provider = service.search_models.first[:provider]

    models = service.search_models(provider: provider)

    expect(models.map { |m| m[:provider] }.uniq).to eq([provider])
  end

  it "raises a 404 for an unknown slug" do
    expect { service.get_model("no-such-model-slug") }
      .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(404) }
  end
end
