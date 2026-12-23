# frozen_string_literal: true

require_relative "worker_link"
require_relative "log"
require_relative "background_thread"

module Samagotchi
  # A child's look at its parent while its question is relayed there: when
  # the parent's worker is gone, its relay card and RelayDesk went with it,
  # so the question's relay mark is cleared (reason parent_gone) and its
  # cards say "answer here" again. Outside the question desk: it clears a
  # mark, never cancels the question. Stops once the question is no longer
  # that relay's.
  module RelayWatcher
    INTERVAL = 2

    module_function

    # @param question_desk [QuestionDesk] the child's (Engine#question_desk)
    # @param parent_dir [String] the parent session's folder (its sidecar)
    # @param live [#call] whether the parent's worker is up
    # @return [Thread]
    def start(question_desk:, question_id:, relay_id:, parent_dir:, interval: INTERVAL,
              live: -> { WorkerLink.resolve(parent_dir, unlink: false).live? })
      BackgroundThread.start("relay-watch", area: :bridge, kind: :loop, report_on_exception: false) do
        loop do
          sleep(interval)
          break unless relayed?(question_desk.pending, question_id, relay_id)
          next if live.call

          Log.info(:bridge, "relay_parent_gone", id: question_id)
          question_desk.annotate(question_id, relayed_to: nil, reason: "parent_gone")
          break
        end
      rescue StandardError => e
        Log.warn(:bridge, "relay_watch_failed", error: e.class.name, message: e.message)
      end
    end

    def relayed?(pending, question_id, relay_id)
      relay = pending&.relayed_to
      return false unless relay.is_a?(Hash) && pending.id.to_s == question_id.to_s

      # both-keys: a nested hash, symbols when made and strings after a reload
      (relay[:relay_id] || relay["relay_id"]).to_s == relay_id.to_s
    end
  end
end
