# frozen_string_literal: true

require "samagotchi/kernel_loop"
require_relative "test_backend"

# The native loop's own specs' kernel: a real KernelLoop over a test tool
# host. A spec that isn't about that loop takes support/test_backend's
# stand-ins; its other helpers (test_client, run_context…) serve both.
module TestKernel
  # @param profile [ModelProfile, Symbol, String, nil] KernelLoop.new's
  # @param services [Hash] ToolHost::Services fields (test_tool_host's)
  def test_kernel(client: test_client, profile: nil, **services)
    Samagotchi::KernelLoop.new(tool_host: test_tool_host(client: client, **services), profile: profile)
  end
end

RSpec.configure { |config| config.include TestKernel }
