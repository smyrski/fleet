# typed: false
# frozen_string_literal: true

# Routes for the appa component (Phase 2): the Fleet approval authority the OpenAPPA
# runtime calls (design §9.6), bound in policies/appa/platform.toml.
post "/appa/authority", to: "appa/authority#create"
