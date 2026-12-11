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

    describe "an Array held under a credential key" do
      it "redacts every String element" do
        body = { "api_key" => %w[sk-1 sk-2], "model" => "gpt-4o" }

        expect(described_class.redact(body)).to eq("api_key" => %w[[REDACTED] [REDACTED]], "model" => "gpt-4o")
      end

      it "redacts strings in nested Arrays and matches the key however it is cased" do
        body = { "x-API-Key" => ["sk-1", ["sk-2"]] }

        expect(described_class.redact(body)).to eq("x-API-Key" => ["[REDACTED]", ["[REDACTED]"]])
      end

      it "redacts the strings of a mixed Array and still walks the other elements" do
        body = { "authorization" => ["Bearer abc", 42, nil, { "password" => "pw", "name" => "x" }] }

        expect(described_class.redact(body)).to eq(
          "authorization" => ["[REDACTED]", 42, nil, { "password" => "[REDACTED]", "name" => "x" }]
        )
      end

      it "leaves an empty Array as it is" do
        expect(described_class.redact("api_key" => [])).to eq("api_key" => [])
      end

      it "does not touch an Array under a key that is not a credential" do
        body = { "stop" => %w[END DONE], "tags" => ["sk-1"], "api_keys" => ["sk-1"] }

        expect(described_class.redact(body)).to eq(body)
      end

      it "leaves logprob tokens alone, in an Array and as a bare key" do
        body = { "logprobs" => { "content" => [{ "token" => "Hello", "top_logprobs" => [{ "token" => "Hi" }] }] },
                 "prompt_cache_key" => ["abc"] }

        expect(described_class.redact(body)).to eq(body)
      end

      it "still depth-limits the elements inside the Array" do
        max = Coolhand::BaseInterceptor::MAX_BODY_DEPTH
        too_deep = (max + 2).times.reduce("leaf" => "x") { |inner, _| { "wrap" => inner } }

        redacted = described_class.redact("api_key" => ["sk-1", too_deep])

        expect(redacted["api_key"][0]).to eq("[REDACTED]")
        expect(redacted.to_s).not_to include("leaf")
        expect(redacted.to_s).to include("[REDACTED]")
      end

      it "replaces the Array when it sits past the depth limit" do
        max = Coolhand::BaseInterceptor::MAX_BODY_DEPTH
        body = (max + 1).times.reduce("api_key" => ["sk-1"]) { |inner, _| { "wrap" => inner } }

        expect(described_class.redact(body).to_s).not_to include("sk-1")
      end

      it "does not mutate the caller's Array" do
        body = { "api_key" => ["sk-1"] }

        described_class.redact(body)

        expect(body).to eq("api_key" => ["sk-1"])
      end
    end
  end
end
