# typed: strict
# frozen_string_literal: true

module Ui
  # Raised when the signed-in user may not see or act on a team's records; rendered as a 403 page.
  class Forbidden < StandardError; end
end
