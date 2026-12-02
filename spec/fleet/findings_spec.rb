# typed: false
# frozen_string_literal: true

require "fleet/findings"

RSpec.describe Fleet::Findings do
  let(:full) do
    {
      "summary" => " api pods OOM-killed after v2.14 ", "status" => "root_cause_identified",
      "hypotheses" => [
        { "statement" => "bad deploy", "confidence" => 80, "status" => "confirmed",
          "evidence" => [{ "source" => "toolu_1", "detail" => "OOMKilled at 12:01" }, { "detail" => "no source" }] },
        { "statement" => "node pressure", "confidence" => 10, "status" => "ruled_out" }
      ],
      "root_cause" => { "statement" => "v2.14 doubled the cache", "confidence" => 85,
                        "evidence" => [{ "source" => "toolu_2", "detail" => "heap 2x" }] },
      "impact" => "5% of checkouts failed for 20 minutes",
      "timeline" => [{ "at" => "12:00Z", "event" => "deploy" }, { "event" => "alert fired" }],
      "action_items" => [
        { "title" => "Roll back", "priority" => "p0", "kind" => "mitigation", "status" => "done", "owner" => "oncall" },
        { "title" => "Cap the cache", "detail" => "size it to the limit", "priority" => "p2", "kind" => "prevention" }
      ]
    }
  end

  describe ".normalize" do
    it "keeps a valid report, strips text, fills defaults and drops blank optionals" do
      out = described_class.normalize(full.merge("impact" => ""))
      expect(out["summary"]).to eq("api pods OOM-killed after v2.14")
      expect(out).not_to have_key("impact")
      expect(out["hypotheses"].first["evidence"]).to eq([{ "detail" => "OOMKilled at 12:01", "source" => "toolu_1" },
                                                         { "detail" => "no source" }])
      expect(out["hypotheses"].last["evidence"]).to eq([])
      expect(out["timeline"]).to eq([{ "event" => "deploy", "at" => "12:00Z" }, { "event" => "alert fired" }])
      expect(out["action_items"].last).to eq("title" => "Cap the cache", "priority" => "p2", "kind" => "prevention",
                                             "status" => "open", "detail" => "size it to the limit")
    end

    it "takes the minimal report with symbol keys" do
      out = described_class.normalize(summary: "looking", status: "investigating")
      expect(out).to eq("summary" => "looking", "status" => "investigating", "hypotheses" => [], "timeline" => [],
                        "action_items" => [])
    end

    it "lists every problem at once" do
      bad = { "summary" => 3, "status" => "done", "extra" => 1, "hypotheses" => "x",
              "root_cause" => { "statement" => "", "confidence" => 0.8, "evidence" => [5] },
              "impact" => "x" * 4_001, "timeline" => [1, { "at" => 4 }],
              "action_items" => [{ "title" => "t", "priority" => "p9", "kind" => "k", "status" => "?" }] }
      expect { described_class.normalize(bad) }.to raise_error(described_class::Invalid) { |e|
        message = e.message
        expect(message).to include("unknown fields: extra", "summary must be a string", "status must be one of")
        expect(message).to include("hypotheses must be a list", "root_cause.statement is required")
        expect(message).to include("root_cause.confidence must be an integer percent")
        expect(message).to include("root_cause.evidence[0] must be an object", "impact is longer than 4000")
        expect(message).to include("timeline[0] must be an object", "timeline[1].event is required")
        expect(message).to include("timeline[1].at must be a string", "action_items[0].priority must be one of")
        expect(message).to include("action_items[0].kind must be one of", "action_items[0].status must be one of")
      }
    end

    it "rejects a non-object, a required summary, a root cause that is not an object and too many entries" do
      expect { described_class.normalize("x") }.to raise_error(described_class::Invalid, /takes an object/)
      expect { described_class.normalize("status" => "investigating", "root_cause" => "x") }
        .to raise_error(described_class::Invalid, /summary is required; root_cause must be an object/)
      many = Array.new(31) { { "title" => "t", "priority" => "p1", "kind" => "follow_up" } }
      expect { described_class.normalize("summary" => "s", "status" => "investigating", "action_items" => many) }
        .to raise_error(described_class::Invalid, /action_items has 31 entries; at most 30/)
      hypotheses = [{ "statement" => "s", "confidence" => 101, "status" => "open" }, 7]
      expect { described_class.normalize("summary" => "s", "status" => "investigating", "hypotheses" => hypotheses) }
        .to raise_error(described_class::Invalid, /hypotheses\[0\].confidence.*hypotheses\[1\] must be an object/)
      items = [8]
      expect { described_class.normalize("summary" => "s", "status" => "investigating", "action_items" => items) }
        .to raise_error(described_class::Invalid, /action_items\[0\] must be an object/)
    end

    it "caps the size of the whole report" do
      timeline = Array.new(50) { { "event" => "e" * 1_000 } }
      expect { described_class.normalize("summary" => "s", "status" => "investigating", "timeline" => timeline) }
        .to raise_error(described_class::Invalid, /bytes as JSON; keep them under 32768/)
    end
  end

  describe "write-up fields" do
    it "fills the investigation sections from the findings" do
      fields = described_class.writeup_fields(described_class.normalize(full))
      expect(fields).to eq(
        "summary" => "api pods OOM-killed after v2.14", "impact" => "5% of checkouts failed for 20 minutes",
        "timeline" => ["12:00Z — deploy", "alert fired"],
        "evidence" => ["toolu_2: heap 2x", "toolu_1: OOMKilled at 12:01", "no source"],
        "root_cause" => "v2.14 doubled the cache (confidence 85%)",
        "follow_ups" => ["[p0, mitigation] Roll back (owner: oncall, done)",
                         "[p2, prevention] Cap the cache: size it to the limit"]
      )
    end

    it "leaves out what the findings do not say and marks an unconfirmed root cause" do
      minimal = described_class.normalize("summary" => "s", "status" => "investigating",
                                          "root_cause" => { "statement" => "maybe dns", "confidence" => 40 })
      expect(described_class.writeup_fields(minimal))
        .to eq("summary" => "s", "root_cause" => "maybe dns (confidence 40%) (unconfirmed)")
      expect(described_class.root_cause_line({ "statement" => "x", "confidence" => 1 }, "inconclusive"))
        .to end_with("(unconfirmed)")
    end

    it "fills only the sections the model left out of an investigation write-up" do
      findings = described_class.normalize(full)
      args = { "template" => "investigation",
               "fields" => { "title" => "t", "summary" => "mine", "timeline" => [], "impact" => nil } }
      filled = described_class.fill_writeup(args, findings)["fields"]
      expect(filled["summary"]).to eq("mine")
      expect(filled["timeline"]).to eq(["12:00Z — deploy", "alert fired"])
      expect(filled["impact"]).to eq("5% of checkouts failed for 20 minutes")
      expect(filled["title"]).to eq("t")
      expect(described_class.fill_writeup({ "template" => "investigation" }, findings)["fields"]["summary"])
        .to eq("api pods OOM-killed after v2.14")
    end

    it "leaves other templates and malformed fields alone" do
      other = { "template" => "postmortem", "fields" => {} }
      expect(described_class.fill_writeup(other, full)).to equal(other)
      odd = { "template" => "investigation", "fields" => "text" }
      expect(described_class.fill_writeup(odd, full)).to equal(odd)
    end
  end

  it "has a one-line headline: the root cause when there is one, else the summary" do
    expect(described_class.headline(described_class.normalize(full))).to eq("v2.14 doubled the cache (85%)")
    expect(described_class.headline("summary" => "still looking")).to eq("still looking")
    expect(described_class.writeup_fields("summary" => "still looking")).to eq("summary" => "still looking")
  end
end
