# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Schema
    # Parses the human-friendly units used in agent.yaml and tool.yaml: durations such as
    # "30s" / "2h" / "90d" and byte sizes such as "1MB" / "512Mi".
    module Units
      extend T::Sig

      DURATION_PATTERN = "^[0-9]+(s|m|h|d)?$"
      BYTES_PATTERN = "^[0-9]+(B|KB|MB|GB|K|M|G|Ki|Mi|Gi)?$"

      DURATION_UNITS = T.let({ "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze,
                             T::Hash[String, Integer])
      BYTE_UNITS = T.let({
        "B" => 1, "K" => 1024, "KB" => 1024, "Ki" => 1024,
        "M" => 1024**2, "MB" => 1024**2, "Mi" => 1024**2,
        "G" => 1024**3, "GB" => 1024**3, "Gi" => 1024**3
      }.freeze, T::Hash[String, Integer])

      # "2h" => 7200. A bare integer is taken as seconds.
      sig { params(value: T.any(String, Integer)).returns(Integer) }
      def self.duration_seconds(value)
        return value if value.is_a?(Integer)

        m = value.match(/\A(\d+)(s|m|h|d)?\z/)
        raise ArgumentError, "invalid duration #{value.inspect} (expected e.g. 30s, 10m, 2h, 90d)" if m.nil?

        Integer(T.must(m[1])) * T.must(DURATION_UNITS[m[2] || "s"])
      end

      # "1MB" => 1048576. A bare integer is taken as bytes.
      sig { params(value: T.any(String, Integer)).returns(Integer) }
      def self.bytes(value)
        return value if value.is_a?(Integer)

        m = value.match(/\A(\d+)(B|KB|MB|GB|K|M|G|Ki|Mi|Gi)?\z/)
        raise ArgumentError, "invalid size #{value.inspect} (expected e.g. 512Mi, 1MB)" if m.nil?

        Integer(T.must(m[1])) * T.must(BYTE_UNITS[m[2] || "B"])
      end
    end
  end
end
