# typed: strict
# frozen_string_literal: true

module Ui
  # Raised by UI controllers for a missing run, approval, agent, or blob; rendered as a 404 page.
  class NotFound < StandardError; end
end
