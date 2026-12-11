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

    it "shows nil when no key is set" do
      expect(described_class.new.inspect).to include("api_key=nil")
    end
  end
end
