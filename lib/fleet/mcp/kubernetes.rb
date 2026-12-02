# typed: strict
# frozen_string_literal: true

require "fleet/mcp/kubernetes/server"

module Fleet
  module MCP
    # The `kubernetes` platform tool service (ADR-0011 §2, design §9.2): cluster state and a
    # few approved changes over the Kubernetes API, with the run's leased service account
    # token. Files:
    #
    #   kubernetes/server.rb     MCP tools from the catalog entry; per-call dispatch
    #   kubernetes/scope.rb      the call against the run's plan: pins, namespaces, lease, cluster
    #   kubernetes/client.rb     the API over HTTPS (Net::HTTP), CA from the cluster config
    #   kubernetes/resources.rb  kinds and their API paths; discovery for the rest
    #   kubernetes/shape.rb      trimming, Secret redaction, rows, output cap
    #   kubernetes/columns.rb    per-kind list columns
    #   kubernetes/reads.rb      get, describe, events, pod_status
    #   kubernetes/nodes.rb      node_status, top
    #   kubernetes/rollouts.rb   revisions and rollout_status
    #   kubernetes/writes.rb     scale, rollout_restart, rollout_undo, cordon, uncordon, delete_pod
    #   kubernetes/drain.rb      drain
    #   kubernetes/request.rb    the allowlisted generic request
    #   kubernetes/quantity.rb   CPU and memory quantities as integers
    module Kubernetes
    end
  end
end
