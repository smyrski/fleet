# typed: false
# frozen_string_literal: true

# Each component owns one file under config/routes/ (Rails `draw`), so components can be
# built and merged independently.
Rails.application.routes.draw do
  draw(:gateway)
  draw(:mcp)
  draw(:slack)
  draw(:appa)
  draw(:ui)
  draw(:ui_live)
  draw(:credentials)
  draw(:chargeback)
end
