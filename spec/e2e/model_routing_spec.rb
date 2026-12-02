# typed: false
# frozen_string_literal: true

# Multi-provider routing (design §11.2, §11.4, §13) through the real brain: the Anthropic
# entry of a platform alias is overloaded, the router falls back to the next entry, lays
# the request out for that provider, and the ledger prices the call at its rates.
RSpec.describe "Multi-provider model routing end to end", :e2e do
  define_method(:run_through) do |agent, fixture|
    deploy_agent(agent)
    fake_llm.load(fixture)
    reply = gateway.start_run("e2e", agent, { "text" => "route me" })
    expect(reply.status).to eq(202)
    outcome = wait_for_workflow(reply.body.fetch("workflow_id"))
    expect(outcome["status"]).to eq("succeeded"), outcome.inspect
    reply.body.fetch("run_id")
  end

  define_method(:requests_by_api) do
    fake_llm.requests.group_by { |r| r["api"] }
  end

  it "falls back from an overloaded Anthropic primary to Triton through default-cheap" do
    run_id = run_through("e2e-route-triton", "routing_triton_fallback")
    by_api = requests_by_api

    # Anthropic was tried first on each turn, with its cache breakpoints, and refused.
    expect(by_api.fetch("anthropic").pluck("status").uniq).to eq([529])
    expect(by_api.fetch("anthropic").first.dig("body", "model")).to start_with("claude-haiku-4-5")
    expect(JSON.generate(by_api.fetch("anthropic").first["body"])).to include("cache_control")

    # Triton got a plain OpenAI-compatible request: no cache markers, max_tokens, system role.
    triton = by_api.fetch("openai")
    expect(triton.size).to eq(2)
    expect(triton.pluck("status")).to eq([200, 200])
    triton.each do |request|
      body = request["body"]
      expect(body["model"]).to eq("llama-3-3-70b-instruct")
      expect(body["max_tokens"]).to eq(1024)
      expect(body).not_to have_key("max_completion_tokens")
      expect(JSON.generate(body)).not_to include("cache_control")
      expect(body["messages"].first["role"]).to eq("system")
    end
    expect(triton.first.dig("body", "tools").map { |t| t.dig("function", "name") }).to include("scripts__echo")

    # Triton rates (micro-USD per Mtok): input 150k, output 300k, cached input 150k.
    # Turn 1: 1200*150k + 40*300k = 192; turn 2: 150*150k + 25*300k + 1000*150k = 180.
    rows = costs(run_id)
    expect(rows.map { |r| [r["turn"], r["provider"], r["model"]] })
      .to eq([[1, "triton", "llama-3-3-70b-instruct"], [2, "triton", "llama-3-3-70b-instruct"]])
    expect(rows.map { |r| r["usage"]["cached_tokens"] }).to eq([0, 1000])
    expect(rows.pluck("cost_usd_micros")).to eq([192, 180])
    expect(store.spend_for_run(run_id)).to eq(372)
    expect(transcript(run_id).map(&:role)).to include("tool")
  end

  it "falls back from an overloaded Anthropic primary to OpenAI through default-smart" do
    run_id = run_through("e2e-route-openai", "routing_openai_fallback")
    by_api = requests_by_api
    expect(by_api.fetch("anthropic").pluck("status").uniq).to eq([529])

    openai = by_api.fetch("openai")
    expect(openai.pluck("status")).to eq([200, 200])
    openai.each do |request|
      body = request["body"]
      expect(body["model"]).to eq("gpt-5")
      expect(body["max_completion_tokens"]).to eq(1024)
      expect(body).not_to have_key("max_tokens")
      expect(JSON.generate(body)).not_to include("cache_control")
      expect(body["messages"].first["role"]).to eq("developer")
    end

    # gpt-5 registry rates (micro-USD per Mtok): input 1.25M, output 10M, cached input 125k.
    # Turn 1: 1200*1.25M + 40*10M = 1900; turn 2: 150*1.25M + 25*10M + 3000*125k = 812.5,
    # rounded half up once over the call to 813. The cached read is priced at a tenth.
    rows = costs(run_id)
    expect(rows.map { |r| [r["provider"], r["model"]] }.uniq).to eq([%w[openai gpt-5]])
    expect(rows.map { |r| r["usage"]["cached_tokens"] }).to eq([0, 3000])
    expect(rows.pluck("cost_usd_micros")).to eq([1900, 813])
    expect(store.spend_for_run(run_id)).to eq(2713)
  end
end
