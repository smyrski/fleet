# typed: false
# frozen_string_literal: true

# Fleet does not use RubyLLM's ActiveRecord integration; opting into the new API silences
# the Railtie's deprecation warning. Provider keys are configured by the brain worker.
RubyLLM.configure do |config|
  config.use_new_acts_as = true
end
