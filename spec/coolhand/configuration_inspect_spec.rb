# frozen_string_literal: true

require "spec_helper"

RSpec.describe Coolhand::Configuration do
  describe "#inspect" do
    it "never prints the API key" do
      config = described_class.new
      config.api_key = "SECRETKEY123"

      expect(config.inspect).not_to include("SECRETKEY123")
      expect(config.inspect).to include("api_key=[REDACTED]")
    end

    it "redacts URL credentials without changing the configured endpoint" do
      config = described_class.new
      url = "https://fixture-user:fixture-pass@example.test/api"
      config.base_url = url

      expect(config.inspect).to include('base_url="https://REDACTED@example.test/api"')
      expect(config.inspect).not_to include("fixture-user", "fixture-pass")
      expect(config.base_url).to eq(url)
    end

    it "redacts percent-encoded credentials and sensitive URL parameters" do
      config = described_class.new
      config.base_url = "https://fixture%40user:fixture%3Apass@example.test/api?api_key=fixture-key#fixture-fragment"

      expect(config.inspect).not_to include("fixture%40user", "fixture%3Apass", "fixture-key", "fixture-fragment")
      expect(config.inspect).to include("example.test/api")
    end

    it "keeps a credential-free URL readable" do
      config = described_class.new
      config.base_url = "https://example.test/api"

      expect(config.inspect).to include('base_url="https://example.test/api"')
    end

    it "can inspect an unset base URL" do
      config = described_class.new
      config.base_url = nil

      expect(config.inspect).to include("base_url=nil")
    end

    context "when sanitizing the base URL raises" do
      let(:url) { "https://fixture-user:fixture-pass@example.test/api?api_key=fixture-key" }
      let(:config) do
        described_class.new.tap do |c|
          c.base_url = url
          c.api_key = "SECRETKEY123"
        end
      end

      before do
        allow(Coolhand::BaseInterceptor).to receive(:sanitize_url).and_raise(RuntimeError, "boom #{url}")
      end

      it "returns a string instead of raising" do
        expect(config.inspect).to be_a(String)
      end

      it "fails closed with a fully redacted base_url" do
        expect(config.inspect).to include('base_url="[REDACTED]"')
      end

      it "leaks neither the raw URL nor its credentials, and still redacts the API key" do
        result = config.inspect

        expect(result).not_to include(url, "fixture-user", "fixture-pass", "fixture-key", "example.test")
        expect(result).not_to include("SECRETKEY123")
        expect(result).to include("api_key=[REDACTED]")
      end
    end

    it "keeps credentials out of pretty_inspect too" do
      config = described_class.new
      config.base_url = "https://fixture-user:fixture-pass@example.test/api"
      config.api_key = "SECRETKEY123"

      expect(config.pretty_inspect).not_to include("fixture-user", "fixture-pass", "SECRETKEY123")
    end

    it "shows nil when no key is set" do
      expect(described_class.new.inspect).to include("api_key=nil")
    end
  end
end
