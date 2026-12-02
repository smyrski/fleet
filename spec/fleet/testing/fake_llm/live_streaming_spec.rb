# typed: false
# frozen_string_literal: true

require "json"
require "net/http"
require_relative "support/live_server"

# Streams over a real WEBrick socket: frames arrive as they are written, a pause holds the
# rest until its gate opens, and a gate that stays shut cuts the connection.
RSpec.describe "FakeLLM streaming over WEBrick" do # rubocop:disable RSpec/DescribeClass
  include FakeLLMLiveServer

  let(:body) do
    { "model" => "claude-sonnet-4-5", "stream" => true, "messages" => [{ "role" => "user", "content" => "go" }] }
  end
  let(:paused) do
    { "text" => "Half written, then the rest.",
      "stream" => { "chunk_chars" => 4, "pause_after_chars" => 12, "pause_gate" => "mid" } }
  end

  # Posts the streamed request on a thread and returns the queue its body chunks land in;
  # the thread's value is :done, or the error that ended the read.
  define_method(:post_stream) do |queue|
    Thread.new do
      uri = URI("#{base_url}/v1/messages")
      Net::HTTP.start(uri.host, uri.port, read_timeout: 10) do |http|
        request = Net::HTTP::Post.new(uri, "content-type" => "application/json")
        request.body = JSON.generate(body)
        http.request(request) do |response|
          queue << [:headers, response["content-type"], response["transfer-encoding"]]
          response.read_body { |chunk| queue << [:chunk, chunk] }
        end
      end
      :done
    rescue IOError, Net::HTTPBadResponse => e
      e
    end
  end

  define_method(:text_until) do |queue, needle|
    received = +""
    received << queue.pop(timeout: 5).last until received.include?(needle)
    received
  end

  it "sends the first events before the pause gate opens and the rest after" do
    load_script("responses" => [paused])
    queue = Queue.new
    reader = post_stream(queue)
    expect(queue.pop(timeout: 5)).to eq([:headers, "text/event-stream; charset=utf-8", "chunked"])
    before = text_until(queue, "\"text\":\"tten\"")
    expect(before).to include("event: message_start", "\"Half\"", "\" wri\"")
    sleep 0.2
    expect(queue).to be_empty
    expect(fake_app.requests.first["status"]).to eq(200)

    fake_app.open_gate("mid")
    after = text_until(queue, "event: message_stop")
    expect(after).to include("\", th\"", "event: message_delta")
    expect(after).not_to include("\"Half\"")
    expect(reader.value).to eq(:done)
  end

  context "when the gate stays shut" do
    let(:hold_timeout_ms) { 150 }

    it "cuts the connection without finishing the chunked body" do
      load_script("responses" => [paused])
      queue = Queue.new
      result = post_stream(queue).value
      expect(result).to be_a(EOFError)
      received = []
      received << queue.pop until queue.empty?
      text = received.filter_map { |kind, chunk| chunk if kind == :chunk }.join
      expect(text).to include("\"tten\"")
      expect(text).not_to include("message_stop")
    end
  end

  it "stops quietly when the client hangs up, and keeps serving" do
    load_script("responses" => [{ "text" => "x" * 64, "stream" => { "chunk_chars" => 1, "delay_ms" => 5 } },
                                { "text" => "next" }])
    socket = TCPSocket.new("127.0.0.1", server.config[:Port])
    payload = JSON.generate(body)
    socket.write("POST /v1/messages HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" \
                 "Content-Length: #{payload.bytesize}\r\n\r\n#{payload}")
    expect(socket.readpartial(4096)).to start_with("HTTP/1.1 200")
    socket.close

    uri = URI("#{base_url}/v1/messages")
    response = Net::HTTP.post(uri, JSON.generate(body.merge("stream" => false)), "content-type" => "application/json")
    expect(JSON.parse(response.body)["content"]).to eq([{ "type" => "text", "text" => "next" }])
  end
end
