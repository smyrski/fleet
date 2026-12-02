# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"

module Fleet
  module Gateway
    # Raised by handlers to end a request with a status and a safe, secret-free message.
    class HttpError < StandardError
      extend T::Sig

      sig { returns(Integer) }
      attr_reader :status

      sig { params(status: Integer, message: String).void }
      def initialize(status, message)
        super(message)
        @status = status
      end
    end

    # Result of handling one trigger event: the HTTP status it maps to and the JSON body.
    class Outcome < T::Struct
      extend T::Sig

      const :status, Integer
      const :body, T::Hash[String, T.untyped]

      # The refusal as a person should read it: the error code with its reason when there is
      # one (`quota_exceeded: team payments daily quota $200.000000 exceeded: ...`).
      sig { returns(String) }
      def error_message
        reason = body["reason"]
        reason.nil? ? body["error"].to_s : "#{body['error']}: #{reason}"
      end
    end
  end
end
