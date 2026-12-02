# typed: strict
# frozen_string_literal: true

require "json"
require "fleet/registry/records"

module Fleet
  module Registry
    class ActiveRecordStore < Store
      # Pure conversions between registry records and table rows (string-keyed attribute
      # hashes). Structured contract fields travel as JSON text; queryable scalars are real
      # columns. Every declared prop becomes a column (nil included, so updates can clear a
      # value) and reading goes through `from_hash` so nested structs and defaults stay with
      # the contracts.
      module Rows
        extend T::Sig

        Row = T.type_alias { T::Hash[String, T.untyped] }

        sig { params(record: AgentVersionRecord).returns(Row) }
        def self.agent_version_row(record)
          row_from(record, %w[plan triggers])
        end

        sig { params(row: Row).returns(AgentVersionRecord) }
        def self.agent_version(row)
          fields = row.slice("team", "name", "bundle_hash", "bundle_uri", "commit_sha", "active", "created_at")
          AgentVersionRecord.from_hash(fields.merge("plan" => JSON.parse(row["plan"]),
                                                    "triggers" => JSON.parse(row["triggers"] || "[]")))
        end

        sig { params(record: TriggerEventRecord).returns(Row) }
        def self.trigger_event_row(record)
          event = record.event
          row_from(record, %w[event]).merge("event_id" => event.id, "team" => event.agent.team,
                                            "name" => event.agent.name, "source" => event.source,
                                            "dedupe_key" => event.dedupe_key, "received_at" => event.received_at)
        end

        sig { params(row: Row).returns(TriggerEventRecord) }
        def self.trigger_event(row)
          fields = row.slice("accepted", "run_id", "reason")
          TriggerEventRecord.from_hash(fields.merge("event" => JSON.parse(row["event"])))
        end

        sig { params(record: RunRecord).returns(Row) }
        def self.run_row(record)
          row_from(record, %w[lineage outcome]).except("agent")
                                               .merge("team" => record.agent.team, "name" => record.agent.name,
                                                      "root_run_id" => record.lineage.root_run_id,
                                                      "parent_run_id" => record.lineage.parent_run_id,
                                                      "depth" => record.lineage.depth)
        end

        sig { params(row: Row).returns(RunRecord) }
        def self.run(row)
          fields = row.slice("run_id", "bundle_hash", "trigger_id", "status", "started_at", "finished_at", "turns",
                             "tool_calls", "spend_usd_micros", "epoch", "workflow_id", "workflow_namespace")
          RunRecord.from_hash(fields.merge("agent" => { "team" => row["team"], "name" => row["name"] },
                                           "lineage" => JSON.parse(row["lineage"]),
                                           "outcome" => parse_or_nil(row["outcome"])))
        end

        sig { params(record: MessageRecord).returns(Row) }
        def self.message_row(record)
          row_from(record, %w[tool_calls])
        end

        sig { params(row: Row).returns(MessageRecord) }
        def self.message(row)
          fields = row.slice("id", "run_id", "epoch", "seq", "role", "content", "tool_call_id", "content_ref",
                             "created_at")
          MessageRecord.from_hash(fields.merge("tool_calls" => JSON.parse(row["tool_calls"])))
        end

        sig { params(record: ToolCallRecord).returns(Row) }
        def self.tool_call_row(record)
          row_from(record, %w[call decision credentials_used])
        end

        sig { params(row: Row).returns(ToolCallRecord) }
        def self.tool_call(row)
          fields = row.slice("run_id", "turn", "idempotency_key", "source", "server", "status", "result_status",
                             "approval_id", "duration_ms", "result_sha256", "result_ref", "created_at")
          ToolCallRecord.from_hash(fields.merge("call" => JSON.parse(row["call"]),
                                                "decision" => parse_or_nil(row["decision"]),
                                                "credentials_used" => JSON.parse(row["credentials_used"])))
        end

        sig { params(record: CostRecord).returns(Row) }
        def self.cost_row(record)
          row_from(record, %w[usage]).except("agent").merge("team" => record.agent.team, "name" => record.agent.name)
        end

        sig { params(record: ApprovalRecord).returns(Row) }
        def self.approval_row(record)
          row_from(record, %w[request decision]).merge("request_id" => record.request.id,
                                                       "run_id" => record.request.run_id)
        end

        sig { params(row: Row).returns(ApprovalRecord) }
        def self.approval(row)
          ApprovalRecord.from_hash("request" => JSON.parse(row["request"]),
                                   "decision" => parse_or_nil(row["decision"]), "created_at" => row["created_at"])
        end

        sig { params(event: AuditEvent).returns(Row) }
        def self.audit_row(event)
          row_from(event, %w[detail])
        end

        sig { params(row: Row).returns(AuditEvent) }
        def self.audit(row)
          fields = row.slice("run_id", "kind", "actor", "created_at")
          AuditEvent.from_hash(fields.merge("detail" => JSON.parse(row["detail"])))
        end

        # One column per declared prop; the props named in `json` are serialized as JSON text
        # (nil stays nil so the column is NULL rather than the string "null").
        sig { params(record: T::Struct, json: T::Array[String]).returns(Row) }
        def self.row_from(record, json)
          data = T.unsafe(record).serialize
          T.unsafe(record.class).props.keys.to_h do |key|
            name = key.to_s
            value = data[name]
            [name, json.include?(name) && !value.nil? ? JSON.generate(value) : value]
          end
        end

        sig { params(text: T.nilable(String)).returns(T.nilable(T::Hash[String, T.untyped])) }
        def self.parse_or_nil(text)
          text.nil? ? nil : JSON.parse(text)
        end
      end
    end
  end
end
