# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

RSpec.describe Coolhand::ModelCatalogService do
  let(:endpoint) { "https://coolhandlabs.com/api/v2/inference_apis" }
  let(:api_key) { nil }
  let(:config) do
    instance_double(Coolhand::Configuration,
      api_key: api_key,
      base_url: "https://coolhandlabs.com/api",
      silent: true,
      environment: "production",
      debug_mode: false)
  end
  let(:service) { described_class.new }

  let(:model) do
    {
      slug: "gpt-4o-mini",
      source_api: "openai",
      provider: "OpenAI",
      model: "gpt-4o-mini",
      per_input_cost_per_token: 1.5e-07,
      per_output_cost_per_token: 6.0e-07,
      context_window: 128_000
    }
  end

  before { allow(Coolhand).to receive(:configuration).and_return(config) }

  def stub_json(url, body, status: 200)
    stub_request(:get, url).to_return(
      status: status,
      body: JSON.generate(body),
      headers: { "Content-Type" => "application/json" }
    )
  end

  describe "Coolhand.model_catalog_service" do
    it "builds the service" do
      expect(Coolhand.model_catalog_service).to be_a(described_class)
    end
  end

  describe "#initialize" do
    it "hangs off the inference_apis collection on the configured base_url" do
      expect(service.api_endpoint).to eq(endpoint)
    end
  end

  describe "authentication" do
    before { stub_json(/inference_apis/, []) }

    it "makes the call and sends no X-API-Key header with no key configured" do
      expect { service.search_models }.not_to raise_error

      expect(WebMock).to(have_requested(:get, endpoint).with { |req| !req.headers.key?("X-Api-Key") })
    end

    context "with a configured key" do
      let(:api_key) { "test-key" }

      it "sends it as X-API-Key" do
        stub_json("#{endpoint}/gpt-4o-mini", model)

        service.search_models
        service.get_model("gpt-4o-mini")

        expect(WebMock).to have_requested(:get, /inference_apis/).with(headers: { "X-API-Key" => "test-key" }).twice
      end
    end
  end

  describe "#search_models" do
    it "lists with no query string and returns the bare array" do
      stub_json(endpoint, [model])

      expect(service.search_models).to eq([model])
      expect(WebMock).to have_requested(:get, endpoint).with(headers: { "Accept" => "application/json" })
      expect(WebMock).to(have_requested(:get, endpoint).with { |req| req.uri.query.nil? })
    end

    it "maps the keywords to Ransack keys" do
      stub_json(/inference_apis/, [])

      service.search_models(source_api: "openai", provider: "OpenAI", model: "mini", model_type: "chat",
        sort: "per_input_cost asc")

      expect(WebMock).to have_requested(:get, endpoint).with(query: {
        "q[source_api_eq]" => "openai", "q[provider_eq]" => "OpenAI", "q[model_cont]" => "mini",
        "q[model_type_eq]" => "chat", "q[s]" => "per_input_cost asc"
      })
    end

    it "percent-encodes the bracket keys" do
      stub_json(/inference_apis/, [])
      allow(Net::HTTP::Get).to receive(:new).and_call_original

      service.search_models(source_api: "openai", model: "mini")

      expect(Net::HTTP::Get).to have_received(:new)
        .with("/api/v2/inference_apis?q%5Bsource_api_eq%5D=openai&q%5Bmodel_cont%5D=mini")
    end

    it "joins list filters with commas, whether given as a String or an Array" do
      stub_json(/inference_apis/, [])

      service.search_models(capability: %w[vision tools], input_modality: "text,image", output_modality: ["text"])

      expect(WebMock).to have_requested(:get, endpoint).with(
        query: { "capability" => "vision,tools", "input_modality" => "text,image", "output_modality" => "text" }
      )
    end

    it "keeps false booleans and omits nil ones" do
      stub_json(/inference_apis/, [])

      service.search_models(available_for_bakeoff: false, include_deprecated: false)
      service.search_models(available_for_bakeoff: true)

      expect(WebMock).to have_requested(:get, endpoint)
        .with(query: { "available_for_bakeoff" => "false", "include_deprecated" => "false" }).once
      expect(WebMock).to have_requested(:get, endpoint).with(query: { "available_for_bakeoff" => "true" }).once
    end

    it "sends raw predicates as q[<key>], arrays as q[<key>][]" do
      stub_json(/inference_apis/, [])
      allow(Net::HTTP::Get).to receive(:new).and_call_original

      service.search_models(predicates: { per_input_cost_lt: 1.0e-06, "provider_in" => %w[A B] })

      expect(Net::HTTP::Get).to have_received(:new).with(
        "/api/v2/inference_apis?q%5Bper_input_cost_lt%5D=1.0e-06&q%5Bprovider_in%5D%5B%5D=A&q%5Bprovider_in%5D%5B%5D=B"
      )
    end

    it "treats blank values as omitted" do
      stub_json(/inference_apis/, [])

      service.search_models(source_api: "  ", provider: "", model: nil, capability: [" ", ""], input_modality: "  ",
        predicates: { x_eq: "", y_in: [], z_in: ["", " "] })

      expect(WebMock).to(have_requested(:get, endpoint).with { |req| req.uri.query.nil? })
    end

    it "treats nil predicates as omitted and drops blank items from list predicates" do
      stub_json(/inference_apis/, [])
      allow(Net::HTTP::Get).to receive(:new).and_call_original

      service.search_models(predicates: nil)
      service.search_models(predicates: { provider_in: ["", "A"] })

      expect(Net::HTTP::Get).to have_received(:new).with("/api/v2/inference_apis")
      expect(Net::HTTP::Get).to have_received(:new).with("/api/v2/inference_apis?q%5Bprovider_in%5D%5B%5D=A")
    end

    it "rejects predicates that are not a Hash before any request" do
      expect { service.search_models(predicates: "provider_eq=X") }
        .to raise_error(Coolhand::Error, /predicates must be a Hash/)
      expect(WebMock).not_to have_requested(:get, /inference_apis/)
    end

    describe "predicate key validation" do
      it "rejects a key with invalid UTF-8 with Coolhand::Error, not an encoding error" do
        key = (+"a\xFF").force_encoding("UTF-8")

        expect do
          service.search_models(predicates: { key => 1 })
        end.to raise_error(Coolhand::Error, /invalid predicate key/)
      end

      ["x][y", "a&b", "a=b", "a b", "", "q[nested]", :"x][y", nil].each do |key|
        it "rejects #{key.inspect} before any request" do
          expect { service.search_models(predicates: { key => 1 }) }
            .to raise_error(Coolhand::Error, /invalid predicate key/)
          expect(WebMock).not_to have_requested(:get, /inference_apis/)
        end
      end

      it "rejects a bad key even when its value is blank" do
        expect { service.search_models(predicates: { "x][y" => "", ok_eq: 1 }) }
          .to raise_error(Coolhand::Error, /invalid predicate key/)
        expect(WebMock).not_to have_requested(:get, /inference_apis/)
      end

      it "names the offending key but truncates a long one" do
        expect { service.search_models(predicates: { ("a&" * 50) => 1 }) }
          .to raise_error(Coolhand::Error) { |e| expect(e.message).not_to include("a&" * 50) }
      end

      it "still sends valid string and symbol keys" do
        stub_json(/inference_apis/, [])

        service.search_models(predicates: { "provider_cont" => "open", per_input_cost_lt: 1 })

        expect(WebMock).to have_requested(:get, endpoint)
          .with(query: { "q[provider_cont]" => "open", "q[per_input_cost_lt]" => "1" }).once
      end
    end

    it "lets a predicate override the keyword for the same Ransack key" do
      stub_json(/inference_apis/, [])

      service.search_models(provider: "Y", predicates: { provider_eq: "X" })

      expect(WebMock).to have_requested(:get, endpoint).with(query: { "q[provider_eq]" => "X" })
    end

    it "raises a 400 HttpError for a bad filter" do
      stub_json(/inference_apis/, { error: "Invalid filter" }, status: 400)

      expect { service.search_models(predicates: { nope_eq: 1 }) }
        .to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(400) }
    end

    it "raises a 429 HttpError when the anonymous limit is exceeded" do
      stub_json(/inference_apis/, { error: "Rate limit exceeded" }, status: 429)

      expect { service.search_models }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(429) }
    end

    it "raises Coolhand::Error when the body is not a JSON array" do
      stub_json(/inference_apis/, { not: "an array" })

      expect { service.search_models }.to raise_error(Coolhand::Error, /not a JSON array/)
    end
  end

  describe "search_models -> get_model round trip" do
    it "looks a listed model up by the slug on its row" do
      record = model.merge(pricing_tiers: [], history: [])
      stub_json("#{endpoint}?q%5Bmodel_cont%5D=mini", [model])
      stub_json("#{endpoint}/gpt-4o-mini", record)

      row = service.search_models(model: "mini").first

      expect(service.get_model(row[:slug])).to eq(record)
      expect(WebMock).to have_requested(:get, "#{endpoint}/gpt-4o-mini")
    end
  end

  describe "#get_model" do
    it "returns the full record" do
      record = model.merge(pricing_tiers: [], history: [])
      stub_json("#{endpoint}/gpt-4o-mini", record)

      expect(service.get_model("gpt-4o-mini")).to eq(record)
    end

    it "percent-encodes the slug as a single path segment" do
      stub_json(/inference_apis/, model)

      service.get_model("a/b?c#d")

      expect(WebMock).to have_requested(:get, "#{endpoint}/a%2Fb%3Fc%23d")
    end

    it "raises a 404 HttpError for an unknown slug" do
      stub_request(:get, "#{endpoint}/nope").to_return(status: 404, body: "")

      expect { service.get_model("nope") }.to raise_error(Coolhand::HttpError) { |e| expect(e.status).to eq(404) }
    end

    [nil, "", "   ", ".", "..", 42].each do |slug|
      it "rejects #{slug.inspect} before any request" do
        expect { service.get_model(slug) }.to raise_error(Coolhand::Error, /slug must be a non-empty string/)
        expect(WebMock).not_to have_requested(:get, /inference_apis/)
      end
    end
  end
end
