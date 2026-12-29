# frozen_string_literal: true

require "spec_helper"
require "webmock/rspec"
require "socket"
require "zlib"

# Responses from the Coolhand API are read into memory, so a misconfigured or compromised base_url (or a
# proxy in front of it) must not be able to make a call buffer without limit.
RSpec.describe Coolhand::ReadRequests do
  let(:templates_url) { "https://coolhandlabs.com/api/v2/llm_request_templates" }
  let(:workloads_url) { "https://coolhandlabs.com/api/v2/workloads" }
  let(:logs_url) { "https://coolhandlabs.com/api/v2/llm_request_logs" }

  before do
    Coolhand.configuration.api_key = "test-private-key"
    Coolhand.configuration.silent = true
    stub_const("#{described_class}::MAX_RESPONSE_BYTES", 100)
  end

  describe "a read (GET)" do
    let(:service) { Coolhand::TemplateService.new }

    it "returns a body that is exactly at the cap" do
      body = JSON.generate(["x" * 96])
      expect(body.bytesize).to eq(100)
      stub_request(:get, /llm_request_templates/).to_return(status: 200, body: body)

      expect(service.search_templates.templates).to eq(["x" * 96])
    end

    it "raises instead of returning a body over the cap" do
      stub_request(:get, /llm_request_templates/).to_return(status: 200, body: JSON.generate(["x" * 200]))

      expect { service.search_templates }
        .to raise_error(Coolhand::Error, /response body is larger than 100 bytes/)
    end

    it "refuses an over-cap Content-Length without reading the body" do
      stub_request(:get, /llm_request_templates/)
        .to_return(status: 200, body: "[]", headers: { "Content-Length" => "101" })

      expect { service.search_templates }
        .to raise_error(Coolhand::Error, /response body is larger than 100 bytes/)
    end

    it "keeps the status and only the start of an over-long error body" do
      stub_request(:get, /llm_request_templates/).to_return(status: 502, body: "e" * 100_000)

      expect { service.search_templates }.to raise_error(Coolhand::HttpError) { |error|
        expect(error.status).to eq(502)
        expect(error.body).to start_with("e" * 8_000).and end_with("... [truncated]")
        expect(error.message).to include("(502)").and end_with("... [truncated]")
      }
    end

    it "still rejects a body-less success as not JSON, as before" do
      stub_request(:get, /llm_request_templates/).to_return(status: 204)

      expect { service.search_templates }.to raise_error(Coolhand::Error, /not valid JSON/)
    end

    it "does not fail an error response whose body is under the read limit" do
      stub_request(:get, /llm_request_templates/).to_return(status: 404, body: "not found")

      expect { service.search_templates }.to raise_error(Coolhand::HttpError, /\(404\): not found\z/)
    end
  end

  describe "a write that acts on the response" do
    let(:service) { Coolhand::WorkloadService.new }

    it "raises instead of returning a body over the cap" do
      stub_request(:put, %r{/workloads/by_key/}).to_return(status: 200, body: JSON.generate({ name: "x" * 200 }))

      expect { service.upsert(key: "k") }
        .to raise_error(Coolhand::Error, /response body is larger than 100 bytes/)
    end

    it "treats a 204 as no result" do
      stub_request(:put, %r{/workloads/by_key/}).to_return(status: 204)

      expect(service.upsert(key: "k")).to be_nil
    end

    it "keeps the status of an over-long error body" do
      stub_request(:put, %r{/workloads/by_key/}).to_return(status: 422, body: "e" * 100_000)

      expect { service.upsert(key: "k") }.to raise_error(Coolhand::HttpError) { |error|
        expect(error.status).to eq(422)
        expect(error.body).to end_with("... [truncated]")
      }
    end
  end

  describe "a log delivery (POST)" do
    let(:service) { Coolhand::ApiService.new }

    def send_log
      service.send_llm_request_log(method: "POST", url: "https://api.openai.com/v1/x", status_code: 200)
    end

    it "still counts a delivery whose success body is over the cap as delivered" do
      stub_request(:post, logs_url).to_return(status: 200, body: JSON.generate({ id: 1, pad: "x" * 200 }))

      expect(send_log).to eq({})
    end

    it "keeps the status of an over-long error body" do
      stub_request(:post, /llm_request_log_feedbacks/).to_return(status: 500, body: "e" * 100_000)

      expect { Coolhand::FeedbackService.new.create_feedback(explanation: "x", sentiment: "like", raise_on_error: true) }
        .to raise_error(Coolhand::HttpError) { |error|
          expect(error.status).to eq(500)
          expect(error.body).to end_with("... [truncated]")
        }
    end
  end

  # What the stubs above cannot show: that the download is cut off rather than read and discarded.
  describe "a server that streams without end" do
    let(:chunk) { "x" * 16_384 }
    let(:total_offered) { 64 * 1024 * 1024 }

    # Serves one response whose body is `total_offered` bytes (chunked, or with a Content-Length when
    # `declared`), and records how many it got to write before the client hung up (or all of them, if
    # it never did).
    def serve(status, declared: false)
      server = TCPServer.new("127.0.0.1", 0)
      written = Queue.new
      thread = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        framing = declared ? "Content-Length: #{total_offered}" : "Transfer-Encoding: chunked"
        socket.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n#{framing}\r\n\r\n")
        written << write_until_closed(socket, declared)
      ensure
        socket&.close
      end
      yield server.addr[1], written
    ensure
      thread&.kill
      server&.close
    end

    def serve_gzipped(text)
      server = TCPServer.new("127.0.0.1", 0)
      thread = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        gzipped = Zlib.gzip(text)
        head = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: #{gzipped.bytesize}\r\n\r\n"
        socket.write(head + gzipped)
      ensure
        socket&.close
      end
      yield server.addr[1]
    ensure
      thread&.kill
      server&.close
    end

    def write_until_closed(socket, declared)
      sent = 0
      while sent < total_offered
        socket.write(declared ? chunk : "#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
        sent += chunk.bytesize
      end
      socket.write("0\r\n\r\n") unless declared
      sent
    rescue Errno::EPIPE, Errno::ECONNRESET
      sent
    end

    # WebMock reads a whole real response before replaying it, so it is switched off for a real socket.
    around do |example|
      WebMock.disable!
      example.run
    ensure
      WebMock.enable!
    end

    before { stub_const("#{described_class}::MAX_RESPONSE_BYTES", 1024 * 1024) }

    it "hangs up on an over-cap success body" do
      serve("200 OK") do |port, written|
        Coolhand.configuration.base_url = "http://127.0.0.1:#{port}"

        expect { Coolhand::TemplateService.new.search_templates }.to raise_error(Coolhand::Error, /larger than/)
        expect(written.pop).to be < total_offered
      end
    end

    it "hangs up on a success body whose Content-Length is over the cap, and still counts a log send as delivered" do
      serve("200 OK", declared: true) do |port, written|
        Coolhand.configuration.base_url = "http://127.0.0.1:#{port}"

        expect(Coolhand::ApiService.new.send_llm_request_log(method: "POST", status_code: 200)).to eq({})
        expect(written.pop).to be < total_offered
      end
    end

    it "hangs up on an error body after reading its start" do
      serve("500 Internal Server Error") do |port, written|
        Coolhand.configuration.base_url = "http://127.0.0.1:#{port}"

        expect { Coolhand::TemplateService.new.search_templates }
          .to raise_error(Coolhand::HttpError) { |error| expect(error.status).to eq(500) }
        expect(written.pop).to be < total_offered
      end
    end

    it "counts a compressed body by its decompressed size" do
      serve_gzipped("a" * (2 * 1024 * 1024)) do |port|
        Coolhand.configuration.base_url = "http://127.0.0.1:#{port}"

        expect { Coolhand::TemplateService.new.search_templates }.to raise_error(Coolhand::Error, /larger than/)
      end
    end
  end
end
