# typed: strict
# frozen_string_literal: true

module Ui
  # Rendering of a run's findings (Fleet::Findings) on the run page and the runs list.
  module FindingsHelper
    extend T::Sig
    include ActionView::Helpers::TagHelper

    HYPOTHESIS_ORDER = T.let({ "confirmed" => 0, "open" => 1, "ruled_out" => 2 }.freeze, T::Hash[String, Integer])

    # An integer percent as a small bar and its number.
    sig { params(percent: T.untyped).returns(ActiveSupport::SafeBuffer) }
    def confidence_meter(percent)
      value = percent.to_i.clamp(0, 100)
      tag.meter(value: value, min: 0, max: 100, title: "#{value}% confidence") + " #{value}%"
    end

    # Confirmed first, then open, then ruled out; most confident first within each.
    sig { params(hypotheses: T::Array[T::Hash[String, T.untyped]]).returns(T::Array[T::Hash[String, T.untyped]]) }
    def sorted_hypotheses(hypotheses)
      hypotheses.sort_by { |h| [HYPOTHESIS_ORDER.fetch(h["status"].to_s, 3), -h["confidence"].to_i] }
    end

    # Action items by kind (mitigation, follow_up, prevention), each by priority.
    sig do
      params(items: T::Array[T::Hash[String, T.untyped]])
        .returns(T::Array[[String, T::Array[T::Hash[String, T.untyped]]]])
    end
    def action_groups(items)
      Fleet::Findings::KINDS.filter_map do |kind|
        group = items.select { |item| item["kind"] == kind }.sort_by { |item| item["priority"].to_s }
        [kind, group] unless group.empty?
      end
    end

    # The runs list's findings cell: status and the one-line headline.
    sig { params(record: T.nilable(Fleet::Registry::FindingsRecord)).returns(String) }
    def findings_line(record)
      return "—" if record.nil?

      findings = record.findings
      line = Fleet::Findings.headline(findings)
      line = "#{line[0, 117]}…" if line.length > 120
      "#{findings['status'].to_s.tr('_', ' ')}: #{line}"
    end
  end
end
