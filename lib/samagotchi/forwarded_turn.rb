# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require_relative "atomic_file"
require_relative "log"
require_relative "session"
require_relative "session_inbox"

module Samagotchi
  # Where a turn forwarded its user's message (Tools::Forward), and which
  # turn runs it there: input/forwarded/<the forwarding turn's enqueued_id>
  # = {"to": [{"session", "turn", "at"}, …]}, beside the session's other
  # per-input records. It belongs to the turn, not to a client: whoever
  # waited for that turn can go on waiting for the one it handed the message
  # to (chi web's Web::AskRoutes#follow). Written before the turn ends, kept
  # SessionInbox::TOMBSTONE_MAX_AGE. It only says where a message went:
  # reading it sends nothing.
  module ForwardedTurn
    DIR = "forwarded"
    # Held over one read-and-write. Hidden, so .prune's look passes it by.
    LOCK = ".lock"

    # +session+: the target's whole id; +turn+: the enqueued_id its turn
    # has, nil when it isn't known that the message arrived; +at+: as saved.
    Entry = Data.define(:session, :turn, :at)

    module_function

    # +to+ added to what +turn+ sent on. Nothing for a turn with no id. Never
    # raises: a write that can't happen is logged, and the forward still
    # counts as sent.
    # @param session_dir [String] the forwarding session's
    # @param turn [String, nil] the forwarding turn's enqueued_id
    # @param to [String] the target session's id
    # @param to_turn [String, nil] the message's turn there
    def record(session_dir, turn, to:, to_turn:, at: Time.now)
      return unless SessionInbox::ENQUEUED_ID_NAME.match?(turn.to_s)

      dir = File.join(session_dir, SessionInbox::INPUT_DIR, DIR)
      FileUtils.mkdir_p(dir)
      File.open(File.join(dir, LOCK), File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        entries = [*entries(session_dir, turn), Entry.new(session: to, turn: to_turn, at: at.utc.iso8601(3))]
        AtomicFile.write(File.join(dir, turn), JSON.generate("to" => entries.map(&:to_h)), perm: 0o600)
      end
    rescue StandardError => e
      Log.warn(:turn, "forwarded_turn_write_failed", to: to, msg: "#{e.class}: #{e.message}")
    end

    # What +turn+ sent on, in order.
    # @return [Array<Entry>] [] without a record, or with one that can't be read
    def entries(session_dir, turn)
      return [] unless SessionInbox::ENQUEUED_ID_NAME.match?(turn.to_s)

      data = JSON.parse(File.read(File.join(session_dir, SessionInbox::INPUT_DIR, DIR, turn.to_s)))
      to = data["to"] if data.is_a?(Hash)
      return [] unless to.is_a?(Array) && to.all?(Hash)

      to.map { |entry| Entry.new(session: entry["session"], turn: entry["turn"], at: entry["at"]) }
    rescue SystemCallError, IOError, JSON::ParserError
      []
    end

    # The one turn a wait for +turn+ can go on with: nil when it sent
    # nothing on, sent more than one message (which answer is meant?), or it
    # isn't known that the message arrived.
    # @return [Entry, nil]
    def followable(session_dir, turn)
      entry, *more = entries(session_dir, turn)
      return nil unless entry && more.empty?

      entry if Session.valid_id?(entry.session) && entry.turn.is_a?(String) && SessionInbox::ENQUEUED_ID_NAME.match?(entry.turn)
    end

    # The records past +max_age+ (SessionInbox.prune_old).
    def prune(session_dir, max_age: SessionInbox::TOMBSTONE_MAX_AGE) = SessionInbox.prune_old(session_dir, DIR, max_age: max_age)
  end
end
