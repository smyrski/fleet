# typed: strict
# frozen_string_literal: true

require "sorbet-runtime"
require "fleet/contracts"
require "fleet/schema/agent_manifest"
require "fleet/controller/catalog"

module Fleet
  module Controller
    # Binds a catalog MCP server's credential needs to the agent's declared credentials
    # (design §9.2 "Credential binding"). The rule is explicit naming, with no fallback:
    #
    # 1. A `tools.mcp` entry names the credentials its server may use in `credentials:`.
    #    Each name must be declared under `spec.credentials` and appear once in its list.
    # 2. Each catalog need (`engine` + `inject`) binds to the one named credential whose
    #    engine matches. None is a missing binding (unless the need is `optional`); more than
    #    one is ambiguous.
    # 3. A catalog entry with two needs on the same engine cannot be bound from a name list,
    #    so it is ambiguous too.
    # 4. A named credential that matches no need is an error: a server never receives a
    #    secret it did not ask for.
    # 5. A platform tool service (ADR-0011) may bind its read tools and its write and
    #    destructive tools separately, `credentials: { read: [...], write: [...] }`; each list
    #    follows rules 1-4, and write tools without a `write` list use the `read` one. An
    #    approval-gated credential (`require_approval: true`) may only be in `write`: the
    #    service leases it for one call whose approval it finds recorded for the run.
    # 6. Any other server (a team's catalog entry, ADR-0010) takes one list and never a gated
    #    credential: it is connected once per run, so its credential could not be limited to
    #    one approved call. A streamable one receives its credential as its one bearer token,
    #    so it has at most one need.
    #
    # Engine alone never selects a credential. The agent's other credentials, even the only
    # one with a matching engine, are never handed to a server it does not name them for.
    # `Validator` reports `errors`; `Resolver` refuses to build a plan with any.
    class CredentialBinding
      extend T::Sig

      class Bound < T::Struct
        const :need, CatalogCredential
        const :credential, Contracts::CredentialSpec
      end

      # The read binding (every tool, or the read tools of a split binding).
      sig { returns(T::Array[Bound]) }
      attr_reader :bindings

      # The write binding of a split binding; empty otherwise.
      sig { returns(T::Array[Bound]) }
      attr_reader :write_bindings

      sig { returns(T::Array[String]) }
      attr_reader :errors

      sig do
        params(entry: CatalogEntry, config: Schema::McpToolConfig,
               declared: T::Array[Contracts::CredentialSpec]).returns(CredentialBinding)
      end
      def self.bind(entry, config, declared)
        new(entry, config, declared).tap(&:run)
      end

      sig do
        params(entry: CatalogEntry, config: Schema::McpToolConfig, declared: T::Array[Contracts::CredentialSpec]).void
      end
      def initialize(entry, config, declared)
        @entry = entry
        @config = config
        @declared = declared
        @bindings = T.let([], T::Array[Bound])
        @write_bindings = T.let([], T::Array[Bound])
        @errors = T.let([], T::Array[String])
      end

      sig { void }
      def run
        if @config.split && !@entry.service
          @errors << "#{@entry.name} is not a platform tool service; only those bind read and write credentials " \
                     "separately. Name its credentials in one list"
          return
        end
        @bindings = bind_list(@config.credentials, @config.split ? "read" : nil)
        @write_bindings = bind_list(@config.write_credentials, "write") unless @config.write_credentials.empty?
        return unless !@entry.service && @entry.transport == "streamable" && @entry.credentials.size > 1

        @errors << "#{@entry.name} is streamable and declares #{@entry.credentials.size} credentials; " \
                   "it can receive one, as its bearer token"
      end

      sig { returns(T::Boolean) }
      def ok?
        @errors.empty?
      end

      private

      # Binds one name list; `list` is "read" or "write" for a split binding, nil otherwise.
      sig { params(names: T::Array[String], list: T.nilable(String)).returns(T::Array[Bound]) }
      def bind_list(names, list)
        where = list.nil? ? "" : " #{list}"
        named = named_credentials(names, where)
        engine_counts = @entry.credentials.map(&:engine).tally
        bound = @entry.credentials.filter_map { |need| bind_need(need, named, engine_counts.fetch(need.engine), where) }
        named.each do |cred|
          check_gate(cred, list)
          next if engine_counts.key?(cred.engine)

          @errors << "credential #{cred.name} (engine #{cred.engine}) is not needed by #{@entry.name}; " \
                     "a server only receives the credentials it declares"
        end
        bound
      end

      sig { params(cred: Contracts::CredentialSpec, list: T.nilable(String)).void }
      def check_gate(cred, list)
        return unless cred.require_approval

        if !@entry.service
          @errors << "credential #{cred.name} requires approval; a catalog server cannot receive it"
        elsif list != "write"
          @errors << "credential #{cred.name} requires approval; bind it under #{@entry.name}'s write " \
                     "credentials, which only an approved write call leases"
        end
      end

      # The declared specs for `names`, reporting unknown and repeated names.
      sig { params(names: T::Array[String], where: String).returns(T::Array[Contracts::CredentialSpec]) }
      def named_credentials(names, where)
        names.tally.each do |name, count|
          @errors << "credential #{name} is named #{count} times#{" in#{where}" unless where.empty?}" if count > 1
        end
        names.uniq.filter_map do |name|
          cred = @declared.find { |c| c.name == name }
          @errors << "unknown credential #{name}; declare it under credentials" if cred.nil?
          cred
        end
      end

      sig do
        params(need: CatalogCredential, named: T::Array[Contracts::CredentialSpec], same_engine: Integer,
               where: String).returns(T.nilable(Bound))
      end
      def bind_need(need, named, same_engine, where)
        if same_engine > 1
          @errors << "#{@entry.name} declares #{same_engine} #{need.engine} credentials; " \
                     "a name list cannot say which goes to #{need.inject}"
          return nil
        end
        candidates = named.select { |c| c.engine == need.engine }
        case candidates.size
        when 1 then Bound.new(need: need, credential: T.must(candidates.first))
        when 0
          return nil if need.optional

          @errors << "#{@entry.name} needs a #{need.engine} credential for #{need.inject}; " \
                     "declare one under credentials and name it in this entry's#{where} credentials"
          nil
        else
          @errors << "#{@entry.name} needs one #{need.engine} credential for #{need.inject} but this entry's" \
                     "#{where} credentials name #{candidates.size}: #{candidates.map(&:name).join(', ')}"
          nil
        end
      end
    end
  end
end
