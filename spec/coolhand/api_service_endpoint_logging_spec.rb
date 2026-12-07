# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"

# base_url may carry userinfo or a `?token=` query. The endpoint ApiService prints goes to host logs,
# so it must be redacted there while the real request URL (built from the raw api_endpoint) is not.
RSpec.describe Coolhand::ApiService do
  let(:base_url) { "https://svc-user:s3cretpass@self-hosted.example.com/api?token=tok-abc123&region=eu" }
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

  def expect_redacted(output)
    expect(output).not_to include("svc-user")
    expect(output).not_to include("s3cretpass")
    expect(output).not_to include("tok-abc123")
    expect(output).to include("self-hosted.example.com")
  end

  describe "feedback logging" do
    it "prints the endpoint without credentials or token" do
      output = capture_stdout { Coolhand::FeedbackService.new.create_feedback(client_unique_id: "abc", like: true) }

      expect(output).to include("📤 Sending to:")
      expect_redacted(output)
    end
  end

  describe "request logging" do
    it "prints the endpoint without credentials or token on every line" do
      output = capture_stdout { Coolhand::LoggerService.new.log_to_api(captured_data) }

      expect(output).to include("🎉 LOGGING OpenAI API Call")
      expect(output).to include("📤 Sending to:")
      expect_redacted(output)
    end
  end

  describe "the real request" do
    it "keeps api_endpoint raw and still sends the unredacted URL" do
      service = Coolhand::LoggerService.new

      expect(service.api_endpoint).to include("svc-user:s3cretpass@")
      expect(service.api_endpoint).to include("token=tok-abc123")

      capture_stdout { service.log_to_api(captured_data) }

      expect(WebMock).to have_requested(:post,
        /self-hosted\.example\.com/).with(query: hash_including("token" => /tok-abc123/))
    end
  end
end
