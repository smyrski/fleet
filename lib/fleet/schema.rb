# typed: strict
# frozen_string_literal: true

require "fleet/schema/units"
require "fleet/schema/validation"
require "fleet/schema/agent_schema"
require "fleet/schema/tool_schema"
require "fleet/schema/front_matter"
require "fleet/schema/agent_manifest"
require "fleet/schema/database_trigger"
require "fleet/schema/queue_trigger"
require "fleet/schema/export"

module Fleet
  # fleet/v1 JSON Schemas and the typed loaders that read an agent directory.
  module Schema
  end
end
