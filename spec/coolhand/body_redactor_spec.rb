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

    it "leaves OpenAI's prompt_cache_key and logprob tokens alone" do
      body = { "prompt_cache_key" => "abc", "token" => "Hello" }

      expect(described_class.redact(body)).to eq(body)
    end
  end
end
