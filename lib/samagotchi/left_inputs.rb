# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "time"
require_relative "log"
require_relative "session_inbox"
require_relative "turn_checkpoint"
require_relative "visitor"

module Samagotchi
  # What a dead worker left, settled by the session's next owner (a worker, a
  # one-shot run) under the lock, before its first turn: the turn it ran
  # (TurnCheckpoint.settle) and the messages it had claimed
  # (input/*.json.processing). A message no turn took waits in input/ again and
  # runs; one that can't be told is shown as a cut turn, never run.
  #
  # "No turn took it" is sure: a turn's first save puts the message's id on the
  # session's mark before any model call or command (Worker#run_engine_turn), and
  # a merge's save does before its claimed file goes (Worker#pending_input_drain).
  module LeftInputs
    # How long after it was sent a message may still run by itself; an older one
    # is only shown. The one place to change it. Keep it under
    # SessionInbox::TOMBSTONE_MAX_AGE: past that, the records that say a message
    # was taken are pruned.
    RUN_MAX_AGE = 24 * 3600

    # mark: the dead turn's InterruptedTurn, nil for none. shown: the claimed
    # files whose text went into the session.
    Settled = Data.define(:mark, :shown) do
      # Whether the caller must save the session.
      def changed? = !mark.nil? || shown.any?

      # The caller saved it: the shown files go (a failed save keeps them for
      # the next owner).
      def saved! = FileUtils.rm_f(shown)
    end

    module_function

    # The files first: the dead turn's mark says which messages it had merged.
    # @param session [Session] loaded, no turn running
    # @param engine [#command_registry, #author_fields]
    # @return [Settled] the caller saves the session when it changed
    def settle(session, session_dir:, engine:)
      left = Left.new(session, session_dir, engine)
      shown = SessionInbox.claimed_input_files(session_dir).sort.select { |file| left.settle_file(file) == :shown }
      mark = TurnCheckpoint.settle(session, session_dir: session_dir)
      shown.each { |file| left.show(file) }
      Settled.new(mark: mark, shown: shown)
    end

    # One start's look at the claimed files of +session+.
    class Left
      def initialize(session, session_dir, engine)
        @session = session
        @session_dir = session_dir
        @engine = engine
      end

      # Moves or deletes the claimed +file+ as its #fate says; a :shown and a
      # :kept one stay.
      # @return [Symbol, nil] the fate; nil when the file system refused
      def settle_file(file)
        input = SessionInbox.read_input(file)
        id = input.origin.enqueued_id.to_s
        fate = fate(file, input, id)
        SessionInbox.mark_merged(@session_dir, id, into: @session.interrupted_turn.enqueued_id) if fate == :merged
        File.rename(file, file.delete_suffix(".processing")) if fate == :queued
        FileUtils.rm_f(file) if %i[merged taken].include?(fate)
        Log.info(:worker, "left_input", fate: fate, enqueued_id: id)
        fate
      rescue SystemCallError => e
        Log.warn(:worker, "left_input_failed", error: e.class.name, msg: e.message)
        nil
      end

      # The message and the note of a cut turn, as a worker killed before its
      # turn's first step leaves them (its images are not shown).
      def show(file)
        input = SessionInbox.read_input(file)
        origin = input.origin
        TurnCheckpoint.new(session: @session, state_dir: nil)
                      .begin_turn(prompt: input.prompt, turn_id: SecureRandom.uuid, enqueued_id: origin.enqueued_id,
                                  author: @engine.author_fields(origin.author, session: @session), client_id: origin.client_id,
                                  source: (origin.client_id if Visitor.of?(origin.client_id, @session)))
        cut = @session.turn_checkpoint
        @session.turn_checkpoint = nil
        @session.messages = cut[:messages]
        @session.interrupted_turn = cut[:marker]
        TurnCheckpoint.settle(@session, session_dir: @session_dir)
      end

      private

      # - :merged: the dead turn's last save has its text.
      # - :taken: a turn took it, or its sender took it back.
      # - :queued: no turn took it, and it is not too old: it runs.
      # - :shown: whether it ran can't be told (no id, or too old).
      # - :kept: nothing to do with it: unreadable; a turn ended after the claim
      #   (an older chi left it); an old command, whose words may be private.
      def fate(file, input, id)
        return :kept if input.prompt.nil?
        return :merged if Array(@session.interrupted_turn&.merged).include?(id)
        return :taken if SessionInbox.input_taken?(@session_dir, @session, id) || SessionInbox.removed?(@session_dir, id)
        return :kept if turn_ended_since?(File.ctime(file))
        return :queued unless id.empty? || File.mtime(file) < Time.now - RUN_MAX_AGE
        return :kept if @engine.command_registry.command?(input.prompt)

        in_conversation?(input.prompt) ? :taken : :shown
      end

      # +at+: a claimed file's ctime, the claim's rename (its mtime is when it
      # was sent).
      def turn_ended_since?(at)
        ended = @session.last_turn&.ended_at
        !ended.nil? && Time.iso8601(ended) > at
      rescue ArgumentError
        true
      end

      def in_conversation?(prompt) = @session.messages.any? { |m| m[:role].to_s == "user" && m[:content] == prompt }
    end
    private_constant :Left
  end
end
