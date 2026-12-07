# frozen_string_literal: true

module RuboCop
  module Cop
    module Samagotchi
      # A thread that can outlive the method starting it goes through
      # Samagotchi::BackgroundThread.start, so the process can list it, name
      # it in a snapshot and log how a loop ended (docs/internals/threads.md).
      # A thread that lives and dies inside one method call (a child's pipe
      # reader, a per-call watchdog, a fan-out joined before returning) stays
      # a plain Thread.new and says why, on its line or the line above:
      #
      #   # bad
      #   @thread = Thread.new { run_loop }
      #
      #   # good
      #   @thread = BackgroundThread.start("session-hub", area: :web, kind: :loop) { run_loop }
      #   reader = Thread.new { out.read } # thread-ok: the child's stdout, joined below
      #
      # Thread.start and Thread.fork count as Thread.new.
      class RawThread < Base
        MSG = "A thread that outlives its method: use BackgroundThread.start(name, area:, kind:) { … }; " \
              'one that ends inside its method carries "# thread-ok: why" (docs/internals/threads.md).'
        TAG = /#\s*thread-ok:\s*\S/
        RESTRICT_ON_SEND = %i[new start fork].freeze

        # @!method thread_new?(node)
        def_node_matcher :thread_new?, "(send (const {nil? cbase} :Thread) {:new :start :fork} ...)"

        def on_send(node)
          return unless thread_new?(node)
          return if tagged?(node.first_line)

          add_offense(node)
        end

        private

        def tagged?(line)
          processed_source.comments.any? { |comment| [line, line - 1].include?(comment.loc.line) && comment.text.match?(TAG) }
        end
      end
    end
  end
end
