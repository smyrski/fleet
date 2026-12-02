# typed: strict
# frozen_string_literal: true

module Ui
  # POST /ui/runs/:run_id/signals/:name — the cancel / pause / resume buttons. The signal
  # goes to the run's workflow through the shared Launcher (design §8.6) and the browser is
  # sent back to the run page with the outcome as a flash message. Only users who can see
  # the run's team may signal it.
  class SignalsController < BaseController
    extend T::Sig

    BUTTONS = %w[cancel pause resume].freeze

    sig { void }
    def create
      run_id = find_run(params[:run_id].to_s).run_id
      name = params[:name].to_s
      raise NotFound, "unsupported signal #{name}" unless BUTTONS.include?(name)

      begin
        Runtime.signals.deliver(run_id, name, {}, actor: "ui:#{user.id}")
        flash[:notice] = "Signal #{name} delivered to run #{run_id} by #{user.id}."
      rescue RunSignals::Undeliverable => e
        flash[:alert] = "Signal #{name} not delivered: #{e.message}."
      end
      redirect_to ui_run_path(run_id), status: :see_other
    end
  end
end
