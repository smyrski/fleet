# typed: strict
# frozen_string_literal: true

module Ui
  # GET /ui/runs (list with filters) and GET /ui/runs/:run_id (transcript with its tool
  # calls and approvals, cost per turn, audit).
  class RunsController < BaseController
    extend T::Sig

    sig { void }
    def index
      filters = { team: filter(:team), agent: filter(:agent), status: filter(:status) }
      runs = queries.runs(**filters, teams: teams)
      render :index, locals: {
        runs: runs, filters: filters, agents: queries.known_agents(teams: teams),
        statuses: Fleet::Contracts::RunStatus::ALL, findings: queries.store.streams.latest_findings(runs.map(&:run_id))
      }
    end

    sig { void }
    def show
      run = find_run(params[:run_id].to_s)
      run_id = run.run_id
      audit = queries.audit(run_id)
      accepted = audit.find { |e| e.kind == "trigger_accepted" }
      costs = queries.costs_for_run(run_id)
      render :show, locals: {
        run: run, audit: audit, trigger_source: accepted&.detail&.fetch("source", nil),
        epochs: queries.messages(run_id).group_by(&:epoch).sort.to_h,
        costs: costs, costs_total: costs.sum(0, &:cost_usd_micros),
        ledger_total: queries.spend_for_run(run_id), children: children(run_id),
        findings: queries.store.streams.findings(run_id), **call_locals(run_id)
      }
    end

    private

    # The run's subagents, each with its subtree's ledger total.
    sig { params(run_id: String).returns(T::Array[[Fleet::Registry::RunRecord, Integer]]) }
    def children(run_id)
      queries.child_runs(run_id).map { |child| [child, queries.spend_for_run(child.run_id)] }
    end

    # Tool call records and approval requests, as lists and indexed by tool call id so the
    # transcript can show each call's outcome next to it.
    sig { params(run_id: String).returns(T::Hash[Symbol, T.untyped]) }
    def call_locals(run_id)
      tool_calls = queries.tool_calls_for_run(run_id)
      approvals = queries.approvals_for_run(run_id)
      { tool_calls: tool_calls, calls_by_id: tool_calls.index_by { |tc| tc.call.id },
        approvals: approvals, approvals_by_call: approvals.index_by { |a| a.request.call.id } }
    end
  end
end
