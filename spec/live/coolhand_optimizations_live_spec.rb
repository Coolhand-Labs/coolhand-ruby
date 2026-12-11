# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "net/http"

# Read-only calls against a running Coolhand server. Not part of the default run: set
#   COOLHAND_SPEC_LIVE_BASE_URL=http://127.0.0.1:3000/api
# to run the unauthenticated checks, and also
#   COOLHAND_SPEC_LIVE_API_KEY=<private key>
# to run the rest. Creates and mutates nothing.
OPTIMIZATIONS_LIVE_BASE = ENV.fetch("COOLHAND_SPEC_LIVE_BASE_URL", "").strip
OPTIMIZATIONS_LIVE_KEY = ENV.fetch("COOLHAND_SPEC_LIVE_API_KEY", "").strip

RSpec.describe Coolhand, if: !OPTIMIZATIONS_LIVE_BASE.empty? do
  let(:service) { Coolhand.optimization_service }

  before do
    WebMock.allow_net_connect!
    Coolhand.configure do |config|
      config.api_key = OPTIMIZATIONS_LIVE_KEY.empty? ? "not-a-real-key" : OPTIMIZATIONS_LIVE_KEY
      config.base_url = OPTIMIZATIONS_LIVE_BASE
      config.silent = true
      config.enabled = false
    end
  end

  after { WebMock.disable_net_connect! }

  def status_of
    yield
    nil
  rescue Coolhand::HttpError => e
    e.status
  end

  def unauthenticated_status(path)
    Net::HTTP.get_response(URI.parse("#{OPTIMIZATIONS_LIVE_BASE}/v2/optimizations#{path}")).code.to_i
  end

  describe "without a valid key" do
    it "answers 401 to a request with no key, on both endpoints" do
      expect(unauthenticated_status("")).to eq(401)
      expect(unauthenticated_status("/anything")).to eq(401)
    end

    it "answers 401 to an invalid key, on both endpoints" do
      Coolhand.configuration.api_key = "not-a-real-key"

      expect(status_of { service.list_optimizations }).to eq(401)
      expect(status_of { service.get_optimization("anything") }).to eq(401)
    end
  end

  describe "with the private key", if: !OPTIMIZATIONS_LIVE_KEY.empty? do
    it "lists optimizations with the required fields and pagination" do
      result = service.list_optimizations(per: 5)

      expect(result.pagination.total_count).to be >= result.optimizations.size
      expect(result.optimizations).to all(include(:id, :title, :status, :optimization_type, :category, :complexity,
        :impact, :client_name, :template_id, :template_name, :workload_name, :created_at))
    end

    it "never fabricates the lifecycle fields: each appears only in its own status" do
      rows = service.list_optimizations(per: 100).optimizations

      completed_keys = %i[completion_source completed_at]
      statuses = ->(keys) { rows.select { |row| keys.any? { |key| row.key?(key) } }.map { |row| row[:status] }.uniq }

      expect(statuses.call(completed_keys) - ["completed"]).to be_empty
      expect(statuses.call([:dismissed_at]) - ["dismissed"]).to be_empty
    end

    it "filters by status and gets one by hashid" do
      row = service.list_optimizations(status: "proposed", per: 1).optimizations.first
      skip "no proposed optimization on this server" unless row

      detail = service.get_optimization(row[:id])

      expect(detail).to include(id: row[:id], status: "proposed")
      expect(detail[:agent_instructions]).to be_a(String)
    end

    it "answers 404 for an unknown id and 422 for a bad sort_by" do
      expect(status_of { service.get_optimization("zzzzzzzzzzzz") }).to eq(404)
      expect(status_of { service.list_optimizations(sort_by: "bogus") }).to eq(422)
    end
  end
end
