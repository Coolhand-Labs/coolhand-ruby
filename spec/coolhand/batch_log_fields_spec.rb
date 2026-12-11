# frozen_string_literal: true

require "spec_helper"
require "logger"
require "coolhand/open_ai/batch_result_processor"
require "coolhand/vertex/batch_result_processor"

# These helpers run inside `rescue` blocks, so they must never raise, whatever bytes a provider sends.
RSpec.describe Coolhand::BatchLogFields do
  let(:broken) { (+"batch_\xFF").force_encoding("UTF-8") }

  it "treats a String with invalid UTF-8 as not matching, instead of raising" do
    expect(described_class.id(broken, /\Abatch_\w+\z/)).to eq("invalid id")
    expect(described_class.status(broken)).to eq("unrecognized")
    expect(described_class.event_type(broken)).to eq("unrecognized")
  end

  it "still passes well-formed values through" do
    expect(described_class.id("batch_abc1", /\Abatch_\w+\z/)).to eq("batch_abc1")
    expect(described_class.status("in_progress")).to eq("in_progress")
    expect(described_class.event_type("batch.completed")).to eq("batch.completed")
  end

  context "with a processor given invalid UTF-8" do
    let(:logger) { instance_double(Logger, info: nil, warn: nil, error: nil) }

    before do
      stub_const("Rails", Class.new)
      allow(Rails).to receive(:logger).and_return(logger)
      Coolhand.configuration.silent = true
    end

    it "does not raise from the OpenAI processor, including its own rescue" do
      expect { Coolhand::OpenAi::BatchResultProcessor.new(event_data: { "id" => broken }).call }.not_to raise_error
      expect(logger).to have_received(:error).with(a_string_including("invalid id")).at_least(:once)
    end

    it "does not raise from the Vertex processor, including its own rescue" do
      info = { "name" => (+"projects/1/locations/us/batchPredictionJobs/\xFF").force_encoding("UTF-8"),
               "state" => "JOB_STATE_SUCCEEDED" }

      expect { Coolhand::Vertex::BatchResultProcessor.new(batch_info: info).call }.not_to raise_error
      expect(logger).to have_received(:error).with(a_string_including("invalid id")).at_least(:once)
    end
  end
end
