# frozen_string_literal: true

require "minitest"
require_relative "../testing"

# Not in testing.rb: `chi bundle check` loads that into a real chi.
Samagotchi::GitEnv.scrub!

module Samagotchi
  module Testing
    # The bundle test kit in Minitest (EXPERIMENTAL, docs/plugins.md): a
    # test case with Helpers (load_bundle, start_session, shipped_bundle,
    # sandbox), each test in its own sandbox, its bundles shut down after it.
    #
    #   class MyBundleTest < Samagotchi::Testing::Case
    #     def test_denies = assert load_bundle(__dir__ + "/..").tool_call({ name: "execute", content: "rm -rf /" }).deny?
    #   end
    class Case < Minitest::Test
      include Helpers

      def before_setup
        super
        enter_sandbox
      end

      def after_teardown
        begin
          unmatched = leave_sandbox
        ensure
          super
        end
        # After the cleanup, and only over a test that passed.
        flunk(FakeHttp.unmatched_message(unmatched)) if !unmatched.empty? && passed?
      end
    end
  end
end
