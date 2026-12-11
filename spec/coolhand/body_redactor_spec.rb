# frozen_string_literal: true

require "spec_helper"

RSpec.describe Coolhand::BodyRedactor do
  describe ".redact" do
    it "redacts common credential key names, however they are cased or separated" do
      names = %w[auth_token apiToken oauth-token api_secret webhook_secret signing_key subscription_key
                 passphrase pwd credentials sas_token connection_string jwt cookie X-Goog-Api-Key]
      body = names.to_h { |name| [name, "SECRET"] }.merge("model" => "gpt-4o")

      redacted = described_class.redact(body)

      expect(redacted.except("model").values.uniq).to eq(["[REDACTED]"])
      expect(redacted["model"]).to eq("gpt-4o")
    end

    it "redacts the key an OpenAI admin or service-account key object returns once" do
      admin = { "object" => "organization.admin_api_key", "id" => "key_1", "value" => "sk-admin-REAL" }
      service = { "object" => "organization.project.service_account.api_key", "value" => "sk-svc-REAL" }

      expect(described_class.redact(admin)).to eq(admin.merge("value" => "[REDACTED]"))
      expect(described_class.redact({ "data" => [service] })).to eq(
        { "data" => [service.merge("value" => "[REDACTED]")] }
      )
    end

    it "leaves a generic value alone when the object is not an API key" do
      body = { "object" => "chat.completion", "value" => "kept" }

      expect(described_class.redact(body)).to eq(body)
    end

    it "leaves OpenAI's prompt_cache_key and logprob tokens alone" do
      body = { "prompt_cache_key" => "abc", "token" => "Hello" }

      expect(described_class.redact(body)).to eq(body)
    end
  end
end
