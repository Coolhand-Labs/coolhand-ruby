# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

RSpec.describe Coolhand::OptimizationService do
  let(:endpoint) { "https://coolhandlabs.com/api/v2/optimizations" }
  let(:service) { Coolhand.optimization_service }
  let(:json_headers) { { "Content-Type" => "application/json" } }
  let(:pagination_headers) do
    { "X-Page" => "1", "X-Per-Page" => "25", "X-Total-Count" => "1", "X-Total-Pages" => "1" }
  end
  let(:person) { { name: "Ada Lovelace", type: "user" } }
  let(:required_fields) do
    {
      id: "o7x2mn4qk1zz",
      title: "Move classification to a cheaper model",
      status: "proposed",
      optimization_type: "improvement",
      category: nil,
      complexity: nil,
      impact: nil,
      client_name: nil,
      template_id: nil,
      template_name: nil,
      workload_name: nil,
      created_at: "2026-12-01T10:00:00Z"
    }
  end
  let(:completed) do
    required_fields.merge(
      status: "completed", category: "cost_reduction", complexity: "low_complexity", impact: "high_impact",
      completion_source: "merged_change_suggestion", completed_at: "2026-12-05T09:30:00Z",
      completed_by: person, work_item_url: "https://example.test/issues/1", completion_note: "Shipped"
    )
  end
  let(:dismissed) do
    required_fields.merge(
      status: "dismissed", reason_code: "not_now", dismissal_explanation: "Next quarter",
      dismissed_by: { name: "Coolhand", type: "coolhand" }, dismissed_at: "2026-12-04T08:00:00Z"
    )
  end

  before do
    Coolhand.configure do |config|
      config.api_key = "test-private-key"
      config.silent = true
      config.enabled = false
    end
  end

  def stub_list(body:, status: 200, headers: pagination_headers)
    stub_request(:get, /optimizations/).to_return(
      status: status, body: JSON.generate(body), headers: headers.merge("Content-Type" => "application/json")
    )
  end

  it "is what Coolhand.optimization_service returns, on the optimizations collection" do
    expect(service).to be_a(described_class)
    expect(service.api_endpoint).to eq(endpoint)
  end

  describe "#list_optimizations" do
    it "sends the private key, asks for JSON and sends no query for no filters" do
      stub_list(body: [])

      service.list_optimizations

      expect(WebMock).to have_requested(:get, endpoint)
        .with(query: {}, headers: { "X-API-Key" => "test-private-key", "Accept" => "application/json" })
    end

    it "maps every keyword onto its wire parameter" do
      stub_list(body: [])

      service.list_optimizations(status: "completed", optimization_type: "improvement", category: "cost_reduction",
        template_id: "t1", workload_id: "w1", optimization_id: "o1", search: "cheaper", days_back: 30,
        sort_by: "created_at_desc", page: 2, per: 10)

      expect(WebMock).to have_requested(:get, endpoint).with(query: {
        "status" => "completed", "optimization_type" => "improvement", "category" => "cost_reduction",
        "template_id" => "t1", "workload_id" => "w1", "optimization_id" => "o1", "search" => "cheaper",
        "days_back" => "30", "sort_by" => "created_at_desc", "page" => "2", "per" => "10"
      })
    end

    it "sends per and never per_page, and rejects a client_id" do
      stub_list(body: [])

      service.list_optimizations(per: 10)

      expect(WebMock).to(have_requested(:get, /optimizations/).with do |req|
        expect(req.uri.query_values).to eq("per" => "10")
      end)
      expect { service.list_optimizations(client_id: "x") }.to raise_error(ArgumentError, /client_id/)
    end

    it "passes an unrecognised filter value straight through, leaving the 422 to the server" do
      stub_list(body: [])

      service.list_optimizations(sort_by: "bogus")

      expect(WebMock).to have_requested(:get, endpoint).with(query: { "sort_by" => "bogus" })
    end

    it "returns the rows as Symbol-keyed Hashes under #optimizations" do
      stub_list(body: [required_fields, completed, dismissed])

      expect(service.list_optimizations.optimizations).to eq([required_fields, completed, dismissed])
    end

    it "keeps the always-present nullable fields as nil" do
      stub_list(body: [required_fields])

      row = service.list_optimizations.optimizations.first

      expect(row).to include(category: nil, complexity: nil, impact: nil, client_name: nil, template_id: nil,
        template_name: nil, workload_name: nil)
    end

    it "leaves absent optional fields out rather than filling them in" do
      stub_list(body: [required_fields])

      row = service.list_optimizations.optimizations.first

      absent = %i[optimization_thesis dismissal_explanation reason_code dismissed_by completed_by reopen_explanation
                  reopened_at warnings pr_number pr_url assignment work_item_url completion_note completion_source
                  completed_at dismissed_at agent_instructions]
      expect(absent.select { |key| row.key?(key) }).to be_empty
    end

    it "carries completion_source and completed_at on a completed optimization only" do
      stub_list(body: [completed, dismissed])

      done, dropped = service.list_optimizations.optimizations

      expect(done).to include(completion_source: "merged_change_suggestion", completed_at: "2026-12-05T09:30:00Z")
      expect(done).not_to have_key(:dismissed_at)
      expect(dropped).to include(dismissed_at: "2026-12-04T08:00:00Z")
      expect(dropped).not_to have_key(:completion_source)
      expect(dropped).not_to have_key(:completed_at)
    end

    it "carries warnings, assignment and pull request fields as nested Symbol-keyed Hashes" do
      row = required_fields.merge(
        warnings: [{ kind: "pr_closed_unmerged", message: "Closed", created_at: "2026-12-02T00:00:00Z",
                     pr_url: "https://example.test/pull/3" }],
        assignment: { assigned_to: person, assigned_at: "2026-12-02T00:00:00Z", days_ago: 5, stale: false },
        pr_number: 3, pr_url: "https://example.test/pull/3"
      )
      stub_list(body: [row])

      found = service.list_optimizations.optimizations.first

      expect(found[:warnings].first).to include(kind: "pr_closed_unmerged", pr_url: "https://example.test/pull/3")
      expect(found[:assignment]).to include(assigned_to: person, days_ago: 5, stale: false)
      expect(found).to include(pr_number: 3)
    end

    it "reads pagination from the response headers" do
      stub_list(
        body: [required_fields],
        headers: { "X-Page" => "3", "X-Per-Page" => "10", "X-Total-Count" => "97", "X-Total-Pages" => "10" }
      )

      expect(service.list_optimizations(page: 3, per: 10).pagination).to eq(
        Coolhand::Pagination.new(
          current_page: 3, per_page: 10, total_count: 97, total_pages: 10, has_next_page: true, has_prev_page: true
        )
      )
    end

    {
      401 => { error: "Invalid API key" },
      404 => { errors: { template_id: ["not found"] } },
      422 => { errors: { sort_by: ["is invalid"] } },
      504 => { errors: { system: ["Query timed out"] } }
    }.each do |status, body|
      it "raises a Coolhand::HttpError carrying #{status}" do
        stub_list(body: body, status: status)

        expect { service.list_optimizations }
          .to raise_error(Coolhand::HttpError, /Optimization request failed \(#{status}\)/) do |e|
            expect(e.status).to eq(status)
          end
      end
    end

    it "raises Coolhand::Error for a body that is not an array" do
      stub_list(body: { not: "an array" })

      expect { service.list_optimizations }.to raise_error(Coolhand::Error, /not a JSON array/)
    end

    it "raises when no API key is configured, before any request" do
      Coolhand.configuration.api_key = nil

      expect { service.list_optimizations }.to raise_error(Coolhand::Error, /API key is required/)
      expect(WebMock).not_to have_requested(:get, /optimizations/)
    end
  end

  describe "#get_optimization" do
    let(:detail) { required_fields.merge(agent_instructions: "# Do the thing") }

    it "fetches by hashid and carries agent_instructions while proposed" do
      stub_request(:get, "#{endpoint}/o7x2mn4qk1zz").to_return(status: 200, body: JSON.generate(detail),
        headers: json_headers)

      expect(service.get_optimization("o7x2mn4qk1zz")).to eq(detail)
      expect(WebMock).to have_requested(:get, "#{endpoint}/o7x2mn4qk1zz")
        .with(query: {}, headers: { "X-API-Key" => "test-private-key" })
    end

    it "has no agent_instructions key once it is no longer proposed, and keeps the lifecycle fields" do
      stub_request(:get, "#{endpoint}/o7x2mn4qk1zz").to_return(status: 200, body: JSON.generate(completed))

      result = service.get_optimization("o7x2mn4qk1zz")

      expect(result).not_to have_key(:agent_instructions)
      expect(result).to include(completion_source: "merged_change_suggestion", completed_at: "2026-12-05T09:30:00Z")
    end

    it "rejects a blank id, a dot segment and a non-String with Coolhand::Error and no request" do
      ["", "  ", ".", "..", nil, 14, []].each do |bad|
        expect { service.get_optimization(bad) }.to raise_error(Coolhand::Error, /get_optimization: id/)
      end
      expect(WebMock).not_to have_requested(:get, /optimizations/)
    end

    it "percent-encodes the id as a single path segment" do
      stub = stub_request(:get, "#{endpoint}/a%2Fb%3Fc").to_return(status: 200, body: "{}")

      service.get_optimization("a/b?c")

      expect(stub).to have_been_requested
    end

    {
      401 => "{\"error\":\"Invalid API key\"}",
      404 => "{\"errors\":{\"id\":[\"not found\"]}}",
      504 => "{\"errors\":{\"system\":[\"Query timed out\"]}}"
    }.each do |status, body|
      it "raises a Coolhand::HttpError carrying #{status}" do
        stub_request(:get, "#{endpoint}/o1").to_return(status: status, body: body)

        expect { service.get_optimization("o1") }.to raise_error(an_object_having_attributes(status: status))
      end
    end
  end
end
