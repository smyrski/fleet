# typed: strict
# frozen_string_literal: true

module Gateway
  class HealthController < BaseController
    extend T::Sig

    sig { void }
    def show
      render json: { status: "ok" }
    end
  end
end
