# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fileutils"

module Fleet
  module Sandbox
    # Keeps full tool outputs on the tmpfs so the model sees a capped view and can page
    # through the rest with `tool.read_more` (design §9.3 step 4, §9.5 `read_more`).
    # Refs look like `sandbox:<call id>`; the file is `<dir>/<call id>`.
    class Outputs
      extend T::Sig

      REF_PREFIX = "sandbox:"
      NOTICE = "\n\n[output truncated: showing %d of %d bytes; call tool.read_more with ref %s]"

      class Stored < T::Struct
        const :content, String
        const :total_bytes, Integer
        const :content_ref, T.nilable(String)
      end

      class Slice < T::Struct
        include Fleet::Contracts::Serializable

        const :ref, String
        const :offset, Integer
        const :content, String
        const :total_bytes, Integer
        const :eof, T::Boolean
      end

      sig { params(dir: String).void }
      def initialize(dir)
        @dir = dir
      end

      # Stores `content` under `call_id` and returns the capped view for the model.
      sig { params(call_id: String, content: String, max_bytes: Integer).returns(Stored) }
      def store(call_id, content, max_bytes)
        bytes = content.b
        total = bytes.bytesize
        return Stored.new(content: content, total_bytes: total, content_ref: nil) if total <= max_bytes

        FileUtils.mkdir_p(@dir)
        File.binwrite(path_for(call_id), bytes)
        ref = "#{REF_PREFIX}#{call_id}"
        view = T.must(bytes.byteslice(0, max_bytes)).force_encoding(Encoding::UTF_8).scrub
        Stored.new(content: view + format(NOTICE, max_bytes, total, ref), total_bytes: total, content_ref: ref)
      end

      sig { params(ref: String, offset: Integer, limit: Integer).returns(Slice) }
      def read_more(ref, offset, limit)
        raise ArgumentError, "unknown ref #{ref.inspect}" unless ref.start_with?(REF_PREFIX)

        call_id = ref.delete_prefix(REF_PREFIX)
        path = path_for(call_id)
        raise ArgumentError, "no output kept for #{ref.inspect}" unless File.file?(path)

        total = File.size(path)
        offset = offset.clamp(0, total)
        chunk = File.binread(path, limit.clamp(0, total - offset), offset).force_encoding(Encoding::UTF_8).scrub
        Slice.new(ref: ref, offset: offset, content: chunk, total_bytes: total, eof: offset + chunk.bytesize >= total)
      end

      sig { params(call_id: String).returns(String) }
      def path_for(call_id)
        raise ArgumentError, "invalid call id #{call_id.inspect}" unless call_id.match?(/\A[\w.-]+\z/)

        File.join(@dir, call_id)
      end
    end
  end
end
