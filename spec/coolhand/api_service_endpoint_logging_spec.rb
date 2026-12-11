# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

# base_url may carry userinfo or a `?token=` query. The endpoint ApiService prints goes to host logs,
# so it must be redacted there while the real request URL (built from the raw api_endpoint) is not.
RSpec.describe Coolhand::ApiService do
  let(:captured_data) do
    { id: "uuid-1", method: "POST", url: "https://api.openai.com/v1/chat/completions",
      request_body: { model: "gpt-4" }, response_body: {}, status_code: 200 }
  end

  before do
    allow(Coolhand).to receive(:log)
    Coolhand.configure do |c|
      c.api_key = "test-key"
      c.silent = false
    end
    Coolhand.configuration.base_url = base_url
    stub_request(:post, /self-hosted\.example\.com/).to_return(status: 200, body: JSON.generate({ id: 1 }))
  end

  def capture_stdout
    original = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = original
  end

  shared_examples "a redacted endpoint print" do
    def expect_redacted(output)
      expect(output).to include("self-hosted.example.com")
      secrets.each { |secret| expect(output).not_to include(secret) }
    end

    it "prints the feedback endpoint without credentials or token" do
      output = capture_stdout { Coolhand::FeedbackService.new.create_feedback(client_unique_id: "abc", like: true) }

      expect(output).to include("📤 Sending to:")
      expect_redacted(output)
    end

    it "prints the request endpoint without credentials or token on every line" do
      output = capture_stdout { Coolhand::LoggerService.new.log_to_api(captured_data) }

      expect(output).to include("🎉 LOGGING OpenAI API Call")
      expect(output).to include("📤 Sending to:")
      expect_redacted(output)
    end

    it "keeps the credentials out of inspect" do
      expect(Coolhand::LoggerService.new.inspect).to include("self-hosted.example.com")
      secrets.each { |secret| expect(Coolhand::LoggerService.new.inspect).not_to include(secret) }
    end

    it "keeps api_endpoint raw" do
      expect(Coolhand::LoggerService.new.api_endpoint).to eq("#{base_url}/v2/llm_request_logs")
    end
  end

  describe "untrusted text in printed lines" do
    let(:base_url) { "https://self-hosted.example.com/api" }

    it "strips control characters from feedback text and ids before printing them" do
      stub_request(:post, /self-hosted\.example\.com/).to_return(status: 200, body: JSON.generate({ id: 1 }))
      output = capture_stdout do
        Coolhand::FeedbackService.new.create_feedback(client_unique_id: "abc\n🔥forged", like: true,
          explanation: "ok\e[31m\nforged line")
      end

      expect(output).not_to include("\e")
      expect(output).to include("Client Unique ID: abc 🔥forged)", "Explanation: ok [31m forged line\n")
    end
  end

  context "when base_url carries userinfo" do
    let(:base_url) { "https://svc-user:s3cretpass@self-hosted.example.com/api" }
    let(:secrets) { %w[svc-user s3cretpass] }

    it_behaves_like "a redacted endpoint print"

    it "still sends the request to the real path" do
      capture_stdout { Coolhand::LoggerService.new.log_to_api(captured_data) }

      expect(WebMock).to have_requested(:post, "https://self-hosted.example.com/api/v2/llm_request_logs")
    end
  end

  context "when base_url carries a sensitive query param" do
    let(:base_url) { "https://self-hosted.example.com/api?token=tok-abc123&region=eu" }
    let(:secrets) { %w[tok-abc123] }

    it_behaves_like "a redacted endpoint print"

    it "still sends the unredacted query" do
      capture_stdout { Coolhand::LoggerService.new.log_to_api(captured_data) }

      expect(WebMock).to have_requested(:post, /self-hosted\.example\.com/)
        .with(query: hash_including("token" => /tok-abc123/))
    end
  end
end
