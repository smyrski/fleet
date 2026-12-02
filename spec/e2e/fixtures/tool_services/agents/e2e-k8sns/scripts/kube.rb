# typed: strict
# frozen_string_literal: true

require "digest"
require "yaml"
require "fleet/sdk"

# Exposed as `scripts__kube`: reads the kubeconfig the sandbox rendered from the run's
# kubernetes lease and reports its namespace and the token's digest, never the token.
class Kube < Fleet::Tool
  extend T::Sig

  description "Report the namespace and token digest of the kubeconfig this call was given."
  credentials ["k8s-ro"]

  sig { params(probe: String).returns(T::Hash[Symbol, T.untyped]) }
  def call(probe:)
    config = YAML.safe_load_file(ENV.fetch("KUBECONFIG"))
    token = config.dig("users", 0, "user", "token").to_s
    { probe: probe, namespace: config.dig("contexts", 0, "context", "namespace"),
      sha256: Digest::SHA256.hexdigest(token) }
  end
end
