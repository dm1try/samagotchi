# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "time"
require_relative "atomic_file"
require_relative "log"
require_relative "session"
require_relative "session_inbox"
require_relative "turn_anchors"
require_relative "turn_checkpoint"

module Samagotchi
  # Whether a session already has an input of an id, and what became of it:
  # the one lookup for a line sent again (chi web's send_id, an ask's
  # request_id), read by chi web before it wakes a worker or writes a file
  # and by the Bridge before it queues (.find). It reads the session's
  # files, so it holds after a worker change.
  #
  # Its own record is input/taken/<enqueued_id> = {kind, digest, at}
  # (.mark_taken): a turn's from its first save on, a command's before it
  # runs. The other files forget (last_turn is one turn's, a reply is only
  # an answered one's); this one stays TOMBSTONE_MAX_AGE. Not in
  # input/settled/: a file there ends a chi send --wait for that id.
  module KnownInput
    TAKEN_DIR = "taken"
    TURN = "turn"
    COMMAND = "command"
    # A command's end (its command_ran's status) that means it never ran: the
    # same id may come again.
    NOT_RUN = %w[busy dropped].freeze

    # +state+: queued, running, done (its turn or command began and is over;
    # also merged into a turn), removed (×), failed (it never ran, or its turn
    # failed and was rolled back: not in the conversation), unknown (a command
    # that started and whose end nobody recorded). +outcome+: a command's
    # (completed, failed), when recorded. +digest+: nil when nothing says which
    # text the id had.
    Known = Data.define(:state, :outcome, :digest) do
      def initialize(state:, outcome: nil, digest: nil) = super

      def queued? = state == :queued

      # Whether the id was another text's. Not told without a digest (a record
      # of an older chi): then it reads as the same line, which doesn't run.
      def other?(digest) = !digest.nil? && !self.digest.nil? && self.digest != digest

      # The answer's fields for a repeat (a 202, nothing queued).
      def to_wire = { "known" => true, "state" => state.to_s, "outcome" => outcome }.compact
    end

    # The refusal of an id that was another text's.
    CONFLICT = { "error" => "enqueued_id_conflict",
                 "detail" => "this message's id was already used for a different one, so it was not sent" }.freeze

    # input/taken/'s record of an id. +restored+: its turn failed and was
    # rolled back.
    Record = Data.define(:kind, :digest, :restored) do
      def turn? = kind != COMMAND
    end

    module_function

    # What an id stands for: the text, the images' files and the anchors.
    # Not the sender (a reloaded page has a new client id) nor the delivery.
    def digest(text, images: [], anchors: nil)
      files = Array(images).filter_map { |image| image[:file] || image["file"] if image.is_a?(Hash) } # both-keys: a file's strings, a caller's symbols
      Digest::SHA256.hexdigest(JSON.generate([text.to_s.strip, files, TurnAnchors.from(anchors).to_file]))
    end

    def digest_of_file(data) = digest(data["prompt"], images: data["images"], anchors: data)

    # @param session [Session, nil] its last_turn and interrupted_turn are read
    # @param live [Boolean] whether a worker runs the session
    # @param held [Symbol, nil] what that worker's memory says
    #   (TurnState#enqueued_state), nil from outside it
    # @return [Known, nil] nil: never taken here, it may run. So is a command
    #   that was refused as busy or dropped before it ran.
    def find(session_dir, enqueued_id, session:, live:, held: nil)
      id = enqueued_id.to_s
      return nil unless SessionInbox::ENQUEUED_ID_NAME.match?(id)

      waiting = SessionInbox.waiting_input_data(session_dir, id)
      record = record(session_dir, id)
      digest = record&.digest || (digest_of_file(waiting) if waiting)
      state, outcome = state(session_dir, id, session: session, live: live, held: held, waiting: waiting, record: record)
      state && Known.new(state: state, outcome: outcome, digest: digest)
    end

    def state(session_dir, id, session:, live:, held:, waiting:, record:)
      return :queued if waiting || %i[queued held].include?(held)
      return :running if held == :running
      return :failed if record&.restored

      mark = session&.interrupted_turn
      return live ? :running : :done if mark && mark.enqueued_id == id

      settled = TurnCheckpoint.settled_turn(session_dir, id)
      return settled_state(settled) if settled
      return record.turn? ? :done : :unknown if record
      return (session.last_turn.outcome == "failed" ? :failed : :done) if session&.last_turn&.enqueued_id == id
      return :done if SessionInbox.input_taken?(session_dir, session, id)
      # Claimed by a worker that hasn't begun it; one that died there left it
      # to the next start (LeftInputs), so it still waits.
      return live ? :running : :queued if SessionInbox.claimed_input?(session_dir, id)
      return :removed if SessionInbox.removed?(session_dir, id)

      :unknown if held
    end
    private_class_method :state

    # A settled record: a command's end (nil for one that didn't run), the
    # turn a dead worker left, or a queued turn that was refused.
    def settled_state(settled)
      if settled.origin == TurnCheckpoint::COMMAND_ORIGIN
        return dropped_command?(settled) ? nil : [:done, settled.outcome]
      end

      settled.cancel_reason == TurnCheckpoint::WORKER_STOPPED ? :done : :failed
    end
    private_class_method :settled_state

    # Whether a settled record is a command's that never ran (busy, dropped).
    def dropped_command?(settled)
      settled.origin == TurnCheckpoint::COMMAND_ORIGIN && NOT_RUN.include?(settled.cancel_reason)
    end

    # Records that the input +enqueued_id+ is taken: from here on it never
    # runs again. Best effort: a failed write is logged, the work goes on.
    # @param restored [Boolean] its turn was rolled back
    def mark_taken(session_dir, enqueued_id, kind:, digest: nil, restored: false, now: Time.now)
      id = enqueued_id.to_s
      return unless SessionInbox::ENQUEUED_ID_NAME.match?(id)

      dir = File.join(session_dir, SessionInbox::INPUT_DIR, TAKEN_DIR)
      FileUtils.mkdir_p(dir)
      AtomicFile.write(File.join(dir, id), JSON.generate({ kind: kind, digest: digest, restored: (true if restored),
                                                           at: now.iso8601(3) }.compact))
    rescue SystemCallError, IOError => e
      Log.warn(:worker, "taken_record_write_failed", error: e.class.name, msg: e.message, enqueued_id: id)
    end

    # The turn that ran it (or merged it) failed and was rolled back.
    def mark_restored(session_dir, enqueued_id)
      digest = record(session_dir, enqueued_id)&.digest
      mark_taken(session_dir, enqueued_id, kind: TURN, digest: digest, restored: true)
    end

    # @return [Record, nil]; one that can't be read still says that it was taken
    def record(session_dir, enqueued_id)
      id = enqueued_id.to_s
      return nil unless SessionInbox::ENQUEUED_ID_NAME.match?(id)

      raw = JSON.parse(File.read(File.join(session_dir, SessionInbox::INPUT_DIR, TAKEN_DIR, id)))
      Record.new(kind: raw["kind"], digest: raw["digest"], restored: raw["restored"] == true)
    rescue Errno::ENOENT, Errno::ENOTDIR
      nil
    rescue JSON::ParserError, SystemCallError, TypeError, NoMethodError
      Record.new(kind: TURN, digest: nil, restored: false)
    end

    def prune(session_dir, max_age: SessionInbox::TOMBSTONE_MAX_AGE)
      SessionInbox.prune_old(session_dir, TAKEN_DIR, max_age: max_age)
    end
  end
end
