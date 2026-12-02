# typed: false
# frozen_string_literal: true

require "stringio"
require "fleet/testing/fake_llm"

RSpec.describe Fleet::Testing::FakeLLM::StreamBody do
  define_method(:stream) do |frames, pause_at: nil, **options|
    Fleet::Testing::FakeLLM::Stream.new(content_type: "text/plain", frames: frames, pause_at: pause_at,
                                        options: Fleet::Testing::FakeLLM::StreamOptions.new(**options))
  end

  let(:gates) { [] }
  let(:sleeps) { [] }
  let(:out) { StringIO.new }

  define_method(:body) do |s, opened: true|
    described_class.new(s, gate: ->(name) { gates.push(name) && opened }, sleeper: ->(ms) { sleeps << ms })
  end

  it "is a streaming body: it responds to call, not each" do
    expect(body(stream([]))).to respond_to(:call)
    expect(body(stream([]))).not_to respond_to(:each)
  end

  it "writes every frame in order, sleeping between frames" do
    body(stream(%w[a b c], delay_ms: 7)).call(out)
    expect(out.string).to eq("abc")
    expect(sleeps).to eq([7, 7])
    expect(gates).to be_empty
  end

  it "waits for the pause gate before the frame at pause_at" do
    seen = []
    s = stream(%w[a b c], pause_at: 2, pause_after_chars: 1, pause_gate: "mid")
    described_class.new(s, gate: ->(name) { seen.push([name, out.string.dup]) && true }).call(out)
    expect(seen).to eq([%w[mid ab]])
    expect(out.string).to eq("abc")
  end

  it "cuts the stream when the gate stays shut" do
    s = stream(%w[a b], pause_at: 1, pause_after_chars: 1, pause_gate: "mid")
    expect { body(s, opened: false).call(out) }
      .to raise_error(Fleet::Testing::FakeLLM::StreamCut, /stream gate "mid" was not released/)
    expect(out.string).to eq("a")
    expect(Fleet::Testing::FakeLLM::StreamCut.ancestors).to include(Errno::ECONNRESET)
  end

  it "stops quietly when the client is gone" do
    [Errno::EPIPE, Errno::ECONNRESET, IOError].each do |error|
      writes = 0
      hung_up = Object.new
      hung_up.define_singleton_method(:write) do |_frame|
        writes += 1
        raise error
      end
      expect { body(stream(%w[a b c])).call(hung_up) }.not_to raise_error
      expect(writes).to eq(1)
    end
  end

  it "sleeps for real by default" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    described_class.new(stream(%w[a b], delay_ms: 20), gate: ->(_) { true }).call(out)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond) - started).to be >= 20
  end
end
