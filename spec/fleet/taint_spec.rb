# typed: false
# frozen_string_literal: true

require "fleet/taint"

RSpec.describe Fleet::Taint do
  let(:spec) do
    Fleet::Contracts::TaintSpec.new(trust_chain: %w[untrusted suspicious trusted],
                                    lowers: { "web__fetch" => "untrusted", "loki__query" => "suspicious" },
                                    requires: { "k8s__scale" => "trusted", "notes__add" => "suspicious" })
  end
  let(:shell) do
    Fleet::Contracts::ToolSchema.new(name: "shell", description: "", input_schema: {}, source: "shell")
  end

  define_method(:call) { |name, arguments = {}| Fleet::Contracts::ToolCall.new(id: "c", name: name, arguments: arguments) }

  it "ranks the chain lowest first; never lowered, or an unknown rank, is the top" do
    expect([nil, "trusted", "bogus", "suspicious", "untrusted"].map { |t| described_class.rank(spec, t) })
      .to eq([2, 2, 2, 1, 0])
    expect(described_class.top(spec)).to eq("trusted")
  end

  it "only ever lowers the run's trust" do
    expect(described_class.after(spec, nil, "loki__query")).to eq("suspicious")
    expect(described_class.after(spec, "untrusted", "loki__query")).to eq("untrusted")
    expect(described_class.after(spec, "suspicious", "web__fetch")).to eq("untrusted")
    expect(described_class.after(spec, "suspicious", "k8s__scale")).to eq("suspicious")
  end

  it "asks the contract's rank, and the top for a shell command the YAML policy holds for approval" do
    expect(described_class.required(spec, shell, "require_approval")).to eq("trusted")
    expect(described_class.required(spec, shell, "allow")).to be_nil
    scale = Fleet::Contracts::ToolSchema.new(name: "k8s__scale", description: "", input_schema: {})
    expect(described_class.required(spec, scale, "allow")).to eq("trusted")
    expect(described_class.short?(spec, "suspicious", "trusted")).to be(true)
    expect(described_class.short?(spec, "suspicious", "suspicious")).to be(false)
    expect(described_class.short?(spec, nil, "trusted")).to be(false)
    expect(described_class.short?(spec, "untrusted", nil)).to be(false)
  end

  it "describes an input by turn, tool and what it was asked, within a bound" do
    expect(described_class.describe(3, call("shell", { "command" => "kubectl logs x" })))
      .to eq("turn 3: shell kubectl logs x")
    long = described_class.describe(1, call("web__fetch", { "url" => "x" * 400 }))
    expect([long.length, long.end_with?("...")]).to eq([described_class::MAX_SOURCE_CHARS, true])
  end

  it "replays recorded calls the way the workflow follows them" do
    finished = [[1, call("k8s__scale")], [2, call("loki__query", { "q" => "a" })], [3, call("web__fetch")]]
    expect(described_class.replay(spec, finished))
      .to eq(["untrusted", ['turn 2: loki__query {"q":"a"}', "turn 3: web__fetch {}"]])
    expect(described_class.replay(spec, [])).to eq([nil, []])
    started = ["suspicious", ["trigger: api event e1"]]
    expect(described_class.replay(spec, finished, started))
      .to eq(["untrusted", ["trigger: api event e1", 'turn 2: loki__query {"q":"a"}', "turn 3: web__fetch {}"]])
  end

  # ADR-0012: every run starts untrusted, its trigger the first untrusted input.
  describe ".initial" do
    let(:started) do
      Fleet::Contracts::TaintSpec.new(trust_chain: spec.trust_chain, lowers: spec.lowers, requires: spec.requires,
                                      start: "suspicious")
    end
    let(:trigger) { Factories.trigger_event(source: "alertmanager", id: "evt_9") }

    define_method(:input) { |**overrides| Factories.run_input(trigger: trigger, **overrides) }

    it "names the trigger by source and event id" do
      expect(described_class.trigger(trigger)).to eq("trigger: alertmanager event evt_9")
    end

    it "starts a run at the plan's start rank because of its trigger" do
      expect(described_class.initial(started, input)).to eq(["suspicious", ["trigger: alertmanager event evt_9"]])
    end

    it "keeps what a subagent inherited, and the lower of the two ranks" do
      inherited = ["trigger: api event evt_1", "turn 1: web__fetch {}"]
      expect(described_class.initial(started, input(trust: "untrusted", tainted_by: inherited)))
        .to eq(["untrusted", inherited])
      expect(described_class.initial(started, input(trust: "trusted", tainted_by: [])))
        .to eq(["suspicious", ["trigger: alertmanager event evt_9"]])
    end

    it "keeps a plan with no start rank (built before runs started untrusted) as it was" do
      expect(described_class.initial(spec, input)).to eq([nil, []])
      expect(described_class.initial(spec, input(trust: "suspicious", tainted_by: ["x"]))).to eq(["suspicious", ["x"]])
    end
  end
end
