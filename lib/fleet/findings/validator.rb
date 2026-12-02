# typed: strict
# frozen_string_literal: true

require "json"
require "sorbet-runtime"

module Fleet
  module Findings
    # Checks one report_findings call and builds its normalized form, collecting every
    # problem so the model can fix them all in one go (Findings.normalize).
    class Validator
      extend T::Sig

      Doc = T.type_alias { T::Hash[String, T.untyped] }

      sig { returns(T::Array[String]) }
      attr_reader :errors

      sig { void }
      def initialize
        @errors = T.let([], T::Array[String])
      end

      sig { params(input: Doc).returns(Doc) }
      def report(input)
        unknown = input.keys - SCHEMA.fetch("properties").keys
        @errors << "unknown fields: #{unknown.join(', ')}" unless unknown.empty?
        out = T.let({ "summary" => text(input["summary"], "summary", required: true),
                      "status" => enum(input["status"], STATUSES, "status") }, Doc)
        root = input["root_cause"]
        out["root_cause"] = root_cause(root) unless root.nil?
        impact = text(input["impact"], "impact")
        out["impact"] = impact unless impact.empty?
        out.merge(lists(input))
      end

      private

      sig { params(input: Doc).returns(Doc) }
      def lists(input)
        { "hypotheses" => list(input["hypotheses"], "hypotheses", MAX_HYPOTHESES) { |h, path| hypothesis(h, path) },
          "timeline" => list(input["timeline"], "timeline", MAX_TIMELINE) { |e, path| timeline_entry(e, path) },
          "action_items" => list(input["action_items"], "action_items", MAX_ACTION_ITEMS) do |item, path|
            action_item(item, path)
          end }
      end

      sig do
        params(value: T.untyped, where: String, max: Integer,
               blk: T.proc.params(item: T.untyped, path: String).returns(T.nilable(Doc))).returns(T::Array[Doc])
      end
      def list(value, where, max, &blk)
        return [] if value.nil?
        return @errors.push("#{where} must be a list").then { [] } unless value.is_a?(Array)

        @errors << "#{where} has #{value.size} entries; at most #{max}" if value.size > max
        value.first(max).each_with_index.filter_map { |item, i| blk.call(item, "#{where}[#{i}]") }
      end

      sig { params(value: T.untyped, where: String).returns(T.nilable(Doc)) }
      def object(value, where)
        return value.transform_keys(&:to_s) if value.is_a?(Hash)

        @errors << "#{where} must be an object"
        nil
      end

      sig { params(value: T.untyped, where: String, required: T::Boolean).returns(String) }
      def text(value, where, required: false)
        if value.nil? || value == ""
          @errors << "#{where} is required" if required
          return ""
        end
        return @errors.push("#{where} must be a string").then { "" } unless value.is_a?(String)

        @errors << "#{where} is longer than #{MAX_TEXT} characters" if value.length > MAX_TEXT
        value.strip
      end

      sig { params(value: T.untyped, allowed: T::Array[String], where: String).returns(String) }
      def enum(value, allowed, where)
        return value if allowed.include?(value)

        @errors << "#{where} must be one of #{allowed.join(', ')}"
        allowed.fetch(0)
      end

      sig { params(value: T.untyped, where: String).returns(Integer) }
      def confidence(value, where)
        return value if value.is_a?(Integer) && value.between?(0, 100)

        @errors << "#{where} must be an integer percent from 0 to 100"
        0
      end

      sig { params(value: T.untyped, where: String).returns(T::Array[Doc]) }
      def evidence(value, where)
        list(value, where, MAX_EVIDENCE) do |raw, path|
          item = object(raw, path)
          next nil if item.nil?

          entry = T.let({ "detail" => text(item["detail"], "#{path}.detail", required: true) }, Doc)
          source = text(item["source"], "#{path}.source")
          entry["source"] = source unless source.empty?
          entry
        end
      end

      sig { params(raw: T.untyped, path: String).returns(T.nilable(Doc)) }
      def hypothesis(raw, path)
        item = object(raw, path)
        return nil if item.nil?

        { "statement" => text(item["statement"], "#{path}.statement", required: true),
          "confidence" => confidence(item["confidence"], "#{path}.confidence"),
          "status" => enum(item["status"], HYPOTHESIS_STATUSES, "#{path}.status"),
          "evidence" => evidence(item["evidence"], "#{path}.evidence") }
      end

      sig { params(raw: T.untyped).returns(T.nilable(Doc)) }
      def root_cause(raw)
        item = object(raw, "root_cause")
        return nil if item.nil?

        { "statement" => text(item["statement"], "root_cause.statement", required: true),
          "confidence" => confidence(item["confidence"], "root_cause.confidence"),
          "evidence" => evidence(item["evidence"], "root_cause.evidence") }
      end

      sig { params(raw: T.untyped, path: String).returns(T.nilable(Doc)) }
      def timeline_entry(raw, path)
        item = object(raw, path)
        return nil if item.nil?

        entry = T.let({ "event" => text(item["event"], "#{path}.event", required: true) }, Doc)
        time = text(item["at"], "#{path}.at")
        entry["at"] = time unless time.empty?
        entry
      end

      sig { params(raw: T.untyped, path: String).returns(T.nilable(Doc)) }
      def action_item(raw, path)
        item = object(raw, path)
        return nil if item.nil?

        entry = T.let({ "title" => text(item["title"], "#{path}.title", required: true),
                        "priority" => enum(item["priority"], PRIORITIES, "#{path}.priority"),
                        "kind" => enum(item["kind"], KINDS, "#{path}.kind"),
                        "status" => enum(item.fetch("status", "open"), ITEM_STATUSES, "#{path}.status") }, Doc)
        %w[detail owner].each do |key|
          value = text(item[key], "#{path}.#{key}")
          entry[key] = value unless value.empty?
        end
        entry
      end
    end
  end
end
