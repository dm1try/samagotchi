# frozen_string_literal: true

require_relative "bundle"
require_relative "fake_http"
require_relative "sandbox"
require_relative "waiting"

module Samagotchi
  module Testing
    # On first use: it loads the Engine, and the kit stays within its file
    # budget (spec/samagotchi/testing/sandbox_spec.rb).
    autoload :LiveSession, File.expand_path("live_session", __dir__)

    # For any test framework: load bundles that #shutdown_bundles stops,
    # in the test's sandbox. The RSpec and Minitest adapters call
    # #enter_sandbox before each test and #leave_sandbox after it.
    module Helpers
      include Waiting

      # The bundle in +dir+ (Bundle.load), shut down after the test.
      def load_bundle(dir, **) = remember_bundle(Bundle.load(dir, sandbox: sandbox, **))

      # A shipped bundle by name (Bundle.shipped), shut down after the test.
      def shipped_bundle(name, **) = remember_bundle(Bundle.shipped(name, sandbox: sandbox, **))

      # A session that runs whole turns with the bundle in +dir+
      # (LiveSession.start: settings:, messages:), closed after the test.
      # @return [LiveSession]
      def start_session(dir, **) = LiveSession.start(dir, sandbox: sandbox, **).tap { |session| (@samagotchi_sessions ||= []) << session }

      # This test's sandbox (entered on first use when no adapter did).
      # @return [Sandbox]
      def sandbox = (@samagotchi_sandbox ||= Sandbox.enter)

      def enter_sandbox = sandbox

      # Shut the loaded bundles down and leave the sandbox, then say what
      # no stub answered: the adapters fail the test with it (only a test
      # that passed: a failure of its own is not hidden). The requests are
      # collected before the shutdown, and nothing is raised before the
      # cleanup is done.
      # @return [Array<FakeHttp::Request>] the ctx.http requests no stub
      #   answered, of every bundle the test loaded and session it started
      # @raise [LiveSession::Unscripted] what a session's #close raised
      def leave_sandbox
        unmatched = [*@samagotchi_bundles, *@samagotchi_sessions].flat_map { |loaded| loaded.http.unmatched }
        shutdown_bundles
        error = close_sessions
        @samagotchi_sandbox&.leave
        @samagotchi_sandbox = nil
        raise error if error

        unmatched
      end

      def shutdown_bundles
        (@samagotchi_bundles || []).reverse_each(&:shutdown)
        @samagotchi_bundles = []
      end

      private

      # Close every session, whatever one of them raises.
      # @return [StandardError, nil] the first error
      def close_sessions
        sessions = (@samagotchi_sessions || []).reverse
        @samagotchi_sessions = []
        sessions.filter_map do |session|
          session.close
          nil
        rescue StandardError => e
          e
        end.first
      end

      def remember_bundle(bundle)
        (@samagotchi_bundles ||= []) << bundle
        bundle
      end
    end
  end
end
