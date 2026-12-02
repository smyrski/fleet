# typed: strict
# frozen_string_literal: true

require "fleet/testing/fake_llm/script"
require "fleet/testing/fake_llm/request_view"
require "fleet/testing/fake_llm/renderer"
require "fleet/testing/fake_llm/event_stream"
require "fleet/testing/fake_llm/stream_renderer"
require "fleet/testing/fake_llm/stream_body"
require "fleet/testing/fake_llm/app"
require "fleet/testing/fake_llm/cache_prefix"

module Fleet
  module Testing
    # A scripted stand-in for the model providers, served by `bin/fleet-fake-llm` and used by
    # the end-to-end suite (docs/e2e.md). Only test tooling loads it; `require "fleet"` does not.
    module FakeLLM
    end
  end
end
