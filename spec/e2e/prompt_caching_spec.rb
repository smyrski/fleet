# typed: false
# frozen_string_literal: true

require "fleet/testing/fake_llm"

# Prompt caching (design §11.2) through the real brain, per provider: a three-turn run
# (two tool calls, then the answer) whose recorded requests each start with everything the
# previous request left in the cache, byte for byte, carrying the cache markers that
# provider takes; and the cache reads and writes the fake reports land in the Postgres
# ledger, priced at the cached rates, and on the run page.
RSpec.describe "Prompt caching end to end", :e2e do
  let(:fake) { Fleet::Testing::FakeLLM }

  # Usage per turn: [uncached input, output, cache read, cache write].
  let(:with_writes) { [[200, 40, 0, 3_000], [50, 30, 3_000, 150], [40, 25, 3_150, 120]] }
  # OpenAI has no cache writes: its automatic cache costs nothing extra to fill.
  let(:without_writes) { [[200, 40, 0, 0], [50, 30, 3_000, 0], [40, 25, 3_150, 0]] }

  define_method(:usage) do |(input, output, read, write)|
    { "input_tokens" => input, "output_tokens" => output, "cache_read_tokens" => read,
      "cache_creation_tokens" => write }
  end

  define_method(:script) do |api, turns|
    { "name" => "prompt-caching-#{api}", "responses" => [
      { "match" => { "api" => api, "contains" => "Trigger source" }, "text" => "Echoing once.",
        "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "one" } }],
        "usage" => usage(turns[0]) },
      { "match" => { "api" => api, "tool" => "scripts__echo", "tool_result" => "ONE" }, "text" => "Echoing twice.",
        "tool_calls" => [{ "name" => "scripts__echo", "arguments" => { "text" => "two" } }],
        "usage" => usage(turns[1]) },
      { "match" => { "api" => api, "tool" => "scripts__echo", "tool_result" => "TWO" },
        "text" => "Echo returned ONE then TWO.", "usage" => usage(turns[2]) }
    ] }
  end

  define_method(:run_through) do |agent, api, turns|
    deploy_agent(agent)
    fake_llm.load(script(api, turns))
    reply = gateway.start_run("e2e", agent, { "text" => "cache me" })
    expect(reply.status).to eq(202)
    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome["status"]).to eq("succeeded"), outcome.inspect
    reply.body.fetch("run_id")
  end

  # Each recorded request's cacheable prefix, checked to extend the one before it.
  define_method(:stable_prefixes) do |api|
    requests = fake_llm.requests
    expect(requests.pluck("api").uniq).to eq([api])
    expect(requests.pluck("status")).to eq([200, 200, 200])
    prefixes = requests.map { |r| fake::CachePrefix.new(fake::RequestView.new(api, r["body"])) }
    prefixes.each_cons(2) do |previous, current|
      expect(current.extends?(previous)).to be(true), "request does not start with the previous cached prefix"
      expect(current.cached_length).to be > previous.cached_length
    end
    [requests, prefixes]
  end

  # The ledger rows' token counts per turn, and their cost in micro-USD.
  define_method(:ledger) do |run_id|
    rows = costs(run_id)
    expect(rows.pluck("turn")).to eq([1, 2, 3])
    keys = %w[input_tokens output_tokens cached_tokens cache_creation_tokens]
    tokens = rows.map { |r| r["usage"].values_at(*keys) }
    [tokens, rows.pluck("cost_usd_micros")]
  end

  it "marks Anthropic requests with cache_control and prices reads and writes at the cached rates" do
    run_id = run_through("e2e-cache-anthropic", "anthropic", with_writes)
    requests, prefixes = stable_prefixes("anthropic")
    # System, last tool and the last transcript row; from turn 2 also the previous request's end.
    expect(prefixes.map(&:markers)).to eq([3, 4, 4])
    bodies = requests.map { |r| JSON.generate(r["body"]) }
    expect(bodies).to all(include('"cache_control":{"type":"ephemeral"}'))
    expect(bodies).not_to include(a_string_including("cachePoint"))
    expect(requests.map { |r| r.dig("body", "tools").last["cache_control"] }).to all(eq("type" => "ephemeral"))

    tokens, micros = ledger(run_id)
    expect(tokens).to eq(with_writes)
    # claude-haiku-4-5 table rates per Mtok: input 1M, output 5M, cache read 100k, cache write 1.25M.
    # Turn 2: 50*1M + 30*5M + 3000*100k + 150*1.25M = 687.5, rounded half up once.
    expect(micros).to eq([4_150, 688, 630])

    page = gateway.get("/ui/runs/#{run_id}",
                       headers: { "X-Fleet-Proxy-Secret" => E2E::Stack::UI_PROXY_SECRET,
                                  "X-Forwarded-Email" => "cache@example.com", "X-Forwarded-Groups" => "e2e" })
    expect(page.status).to eq(200)
    # Turn 3 read 3150 of 3310 prompt tokens from cache.
    expect(page.raw).to include("Cache hit").and include(">95%<").and include(">0%<")
  end

  it "marks Bedrock Converse requests with cachePoint blocks and records Converse cache usage" do
    run_id = run_through("e2e-cache-bedrock", "bedrock", with_writes)
    requests, prefixes = stable_prefixes("bedrock")
    # RubyLLM sends the regional inference profile the registry lists for the model.
    # The brain streams (ConverseStream); the request body and its cachePoint blocks are the same.
    expect(requests.pluck("path").uniq).to eq(["/model/us.anthropic.claude-haiku-4-5-20251001-v1:0/converse-stream"])
    expect(prefixes.map(&:markers)).to eq([3, 4, 4])
    point = { "cachePoint" => { "type" => "default" } }
    requests.each do |request|
      body = request["body"]
      expect(JSON.generate(body)).not_to include("cache_control")
      expect(body["system"].last).to eq(point)
      expect(body.dig("toolConfig", "tools").last).to eq(point)
      # Converse turns alternate: the trailing context folds into the last user turn.
      expect(body["messages"].pluck("role").each_cons(2).none? { |a, b| a == b }).to be(true)
      expect(body["messages"].last["content"].last["text"]).to start_with("Run context:")
    end

    tokens, micros = ledger(run_id)
    expect(tokens).to eq(with_writes)
    # E2E::MODEL_PRICES pins the US profile at 1.1M input, 5.5M output, 110k cache read and
    # 1.375M cache write per Mtok. Turn 2: 55 + 165 + 330 + 206.25, rounded half up once.
    expect(micros).to eq([4_565, 756, 693])
  end

  it "keeps OpenAI's prefix byte-identical with one prompt cache key per agent version" do
    run_id = run_through("e2e-cache-openai", "openai", without_writes)
    requests, prefixes = stable_prefixes("openai")
    expect(prefixes.map(&:markers)).to eq([0, 0, 0])
    bodies = requests.map { |r| JSON.generate(r["body"]) }
    expect(bodies).not_to include(a_string_including("cache_control"))
    expect(bodies).not_to include(a_string_including("cachePoint"))
    keys = requests.map { |r| r.dig("body", "prompt_cache_key") }
    expect(keys.uniq.size).to eq(1)
    expect(keys.first).to match(/\Afleet-\h{32}\z/)

    tokens, micros = ledger(run_id)
    expect(tokens).to eq(without_writes)
    # gpt-5 registry rates per Mtok: input 1.25M, output 10M, cache read 125k.
    expect(micros).to eq([650, 738, 694])
  end
end
