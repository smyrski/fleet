# typed: strict
# frozen_string_literal: true

module Registry
  # One case of one replay eval (design §15); `baseline`, `failures` and `judge` are JSON.
  class EvalResult < Row
    self.table_name = "eval_results"
  end
end
