# typed: strict
# frozen_string_literal: true

require "fleet/controller/config"
require "fleet/controller/catalog"
require "fleet/controller/script_introspector"
require "fleet/controller/builtins"
require "fleet/controller/prompt"
require "fleet/controller/resolver"
require "fleet/controller/summary"
require "fleet/controller/validator"
require "fleet/controller/appa"
require "fleet/controller/bundle"

module Fleet
  # The GitOps controller: catalog, validation, plan resolution and bundle building.
  module Controller
  end
end
