# typed: strict
# frozen_string_literal: true

require "json"
require "time"
require "yaml"
require "sorbet-runtime"
require "fleet/mcp/kubernetes/resources"

module Fleet
  module MCP
    module Kubernetes
      # Model-friendly output: objects trimmed of noise, Secret values never shown, lists as
      # aligned rows, ages instead of timestamps, and a hard cap on the whole answer.
      module Shape
        extend T::Sig

        Obj = T.type_alias { T::Hash[String, T.untyped] }

        # Keys dropped wherever they appear: bookkeeping that says nothing about health.
        NOISE = %w[managedFields selfLink terminationMessagePath terminationMessagePolicy schedulerName
                   dnsPolicy enableServiceLinks].freeze
        # Annotations dropped from metadata: whole copies of the object, or controller state.
        NOISY_ANNOTATIONS = %w[kubectl.kubernetes.io/last-applied-configuration
                               deployment.kubernetes.io/desired-replicas
                               deployment.kubernetes.io/max-replicas].freeze
        ANNOTATION_MAX = 200
        MESSAGE_MAX = 300

        # A copy of `object` fit for a model: noise and empty values removed, long annotation
        # values cut, and a Secret's values (or every item's, for a SecretList) replaced by their
        # sizes. `secret` forces the redaction (the caller asked for the secrets resource).
        sig { params(object: T.untyped, secret: T::Boolean).returns(T.untyped) }
        def self.trim(object, secret: false)
          redact(prune(deep_copy(object)), secret: secret)
        end

        # Redacts in place, recursively: any object of kind Secret, the items of a SecretList,
        # and `object` itself when `secret` is true. Applied to every answer of `request` too.
        sig { params(object: T.untyped, secret: T::Boolean).returns(T.untyped) }
        def self.redact(object, secret: false)
          case object
          when Hash
            kind = object["kind"]
            if kind == "SecretList" || (secret && object["items"].is_a?(Array))
              Array(object["items"]).each { |item| redact(item, secret: true) }
              return object
            end

            redact_values(object) if secret || kind == "Secret"
            object.each_value { |value| redact(value) }
          when Array then object.each { |item| redact(item, secret: secret) }
          end
          object
        end

        sig { params(object: Obj).void }
        def self.redact_values(object)
          %w[data stringData].each do |key|
            values = object[key]
            next unless values.is_a?(Hash)

            object[key] = values.to_h { |k, v| [k, "[redacted: #{v.to_s.bytesize} bytes]"] }
          end
        end

        sig { params(value: T.untyped).returns(T.untyped) }
        def self.deep_copy(value)
          JSON.parse(JSON.generate(value))
        end

        sig { params(value: T.untyped).returns(T.untyped) }
        def self.prune(value)
          case value
          when Hash
            value.each_with_object({}) do |(key, inner), out|
              next if NOISE.include?(key)

              inner = annotations(inner) if key == "annotations"
              kept = prune(inner)
              out[key] = kept unless empty?(kept)
            end
          when Array then value.map { |item| prune(item) }.reject { |item| empty?(item) }
          else value
          end
        end

        sig { params(value: T.untyped).returns(T.untyped) }
        def self.annotations(value)
          return value unless value.is_a?(Hash)

          kept = NOISY_ANNOTATIONS.each_with_object(value.dup) { |key, out| out.delete(key) }
          kept.transform_values do |v|
            text = v.to_s
            text.length > ANNOTATION_MAX ? "#{text[0, ANNOTATION_MAX]}... [#{text.length} chars]" : text
          end
        end

        sig { params(value: T.untyped).returns(T::Boolean) }
        def self.empty?(value)
          value.nil? || ((value.is_a?(Hash) || value.is_a?(Array) || value.is_a?(String)) && value.empty?)
        end

        sig { params(object: T.untyped).returns(String) }
        def self.yaml(object)
          YAML.dump(object).delete_prefix("---\n")
        end

        # Aligned columns, two spaces apart; a cell's newlines become spaces.
        sig { params(headers: T::Array[String], rows: T::Array[T::Array[T.untyped]]).returns(String) }
        def self.table(headers, rows)
          cells = [headers] + rows.map { |row| row.map { |cell| cell.to_s.tr("\n", " ") } }
          widths = headers.each_index.map { |i| cells.map { |row| row[i].to_s.length }.max.to_i }
          cells.map do |row|
            row.each_with_index.map { |cell, i| i == row.size - 1 ? cell.to_s : cell.to_s.ljust(widths.fetch(i)) }
               .join("  ").rstrip
          end.join("\n")
        end

        # "45s", "12m", "3h", "2d" since `timestamp` (RFC3339); "<unknown>" without one.
        sig { params(timestamp: T.untyped, now: Time).returns(String) }
        def self.age(timestamp, now)
          time = self.time(timestamp)
          return "<unknown>" if time.nil?

          seconds = [(now - time).to_i, 0].max
          return "#{seconds}s" if seconds < 120
          return "#{seconds / 60}m" if seconds < 7200
          return "#{seconds / 3600}h" if seconds < 172_800

          "#{seconds / 86_400}d"
        end

        sig { params(timestamp: T.untyped).returns(T.nilable(Time)) }
        def self.time(timestamp)
          return nil if timestamp.nil? || timestamp.to_s.empty?

          Time.iso8601(timestamp.to_s)
        rescue ArgumentError
          nil
        end

        sig { params(text: T.untyped).returns(String) }
        def self.message(text)
          line = text.to_s.tr("\n", " ").strip
          line.length > MESSAGE_MAX ? "#{line[0, MESSAGE_MAX]}..." : line
        end

        sig { params(text: String, max_bytes: Integer).returns(String) }
        def self.cap(text, max_bytes)
          return text if text.bytesize <= max_bytes

          notice = "\n[truncated: #{text.bytesize} bytes in all; narrow the call with a name, namespace, " \
                   "selector or limit]"
          T.must(text.byteslice(0, max_bytes)).scrub("") + notice
        end

        # A label selector string (as labelSelector takes it) from a LabelSelector object.
        sig { params(selector: T.untyped).returns(String) }
        def self.selector(selector)
          return "" unless selector.is_a?(Hash)

          labels = (selector["matchLabels"] || {}).map { |k, v| "#{k}=#{v}" }
          expressions = Array(selector["matchExpressions"]).map do |e|
            key = e["key"]
            values = Array(e["values"]).join(",")
            case e["operator"]
            when "In" then "#{key} in (#{values})"
            when "NotIn" then "#{key} notin (#{values})"
            when "Exists" then key.to_s
            else "!#{key}"
            end
          end
          (labels + expressions).join(",")
        end

        # The controlling owner reference of `object`, if any.
        sig { params(object: Obj).returns(T.nilable(Obj)) }
        def self.controller(object)
          Array(object.dig("metadata", "ownerReferences")).find { |r| r["controller"] == true }
        end

        # Whether `object` is controlled by the object with `uid`.
        sig { params(object: Obj, uid: T.untyped).returns(T::Boolean) }
        def self.owned_by?(object, uid)
          Array(object.dig("metadata", "ownerReferences")).any? { |r| r["uid"] == uid && r["controller"] == true }
        end

        # The container images of a pod template (or pod spec holder), comma-separated.
        sig { params(template: T.untyped).returns(String) }
        def self.images(template)
          spec = template.is_a?(Hash) ? template["spec"] : nil
          return "" unless spec.is_a?(Hash)

          Array(spec["containers"]).map { |c| c["image"] }.compact.join(",")
        end
      end
    end
  end
end
