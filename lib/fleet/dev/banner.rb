# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/dev/config"
require "fleet/dev/secrets"

module Fleet
  module Dev
    # What `bin/dev up` prints once everything answers: where to click, how to sign in, and
    # copy-pasteable ways to start a run. Secrets appear only as shell variables set by
    # `eval "$(bin/dev env)"`, except the UI password, which a browser prompt needs.
    class Banner
      extend T::Sig

      sig { params(config: Config, secrets: Secrets).void }
      def initialize(config, secrets)
        @config = config
        @secrets = secrets
      end

      sig { returns(String) }
      def to_s
        gateway = @config.gateway_url
        <<~TEXT

          fleet is up (project #{@config.project}, LLM: #{llm})

            Fleet UI      #{gateway}/ui           user: anything, password: #{@secrets.ui_password}
            Catalog       #{gateway}/ui/agents
            Chargeback    #{gateway}/ui/chargeback
            Spend         #{gateway}/ui/spend
            Temporal UI   #{@config.url('temporal_ui')}
            Gateway       #{gateway}/healthz
            Postgres      #{@config.database_url}
          #{optional}
          Start a run (in another terminal):

            bin/dev trigger hello '{"name":"you"}'     # POST /api/runs for demo/hello
            bin/dev trigger alert                       # Alertmanager webhook for payments/k8s-alert-triage
            bin/dev trigger sqs '{"id":"1","name":"queue"}'   # SQS message on #{Config::QUEUE}

          or by hand:

            eval "$(bin/dev env)"
            curl -sS "$FLEET_GATEWAY_URL/api/runs" -H "Authorization: Bearer $FLEET_API_TOKEN" \\
              -H 'Content-Type: application/json' -d '{"team":"demo","agent":"hello","input":{"name":"curl"}}'
            bin/fleet agent status demo/hello
            aws --endpoint-url #{@config.url('sqs')} --region us-east-1 sqs send-message \\
              --queue-url "$FLEET_DEV_QUEUE_URL" --message-body '{"id":"2","name":"aws"}'

          Logs: bin/dev logs [rails|brain|control|<service>]   Stop: Ctrl-C (containers keep running), then bin/dev down
        TEXT
      end

      private

      sig { returns(String) }
      def llm
        @config.fake_llm? ? "fake (deploy/dev/fake_llm.yaml)" : "real (provider keys from .env)"
      end

      sig { returns(String) }
      def optional
        lines = []
        lines << "  Fake LLM      #{@config.url('fake_llm')}/_fake/requests" if @config.fake_llm?
        lines << "  Source DB     #{@config.source_database_url}" if @config.source_db
        lines << "  Vault         #{@config.url('vault')}   token: root" if @config.vault
        lines << "  OpenAPPA      #{@config.url('appa')}" if @config.appa
        lines.empty? ? "" : "#{lines.join("\n")}\n"
      end
    end
  end
end
