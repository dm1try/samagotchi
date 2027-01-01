# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "../archive_store"
require_relative "../atomic_file"
require_relative "../last_forward"
require_relative "../log"
require_relative "../reply_wait"
require_relative "../session"
require_relative "../session_inbox_delivery"

module Samagotchi
  module Web
    # A thin client's `last` (POST /api/sessions/last/ask,
    # docs/thin-clients.md "Your last session"): the session that most
    # recently got an owner's thin-client ask (an /ask, or a create that
    # answers its first turn), kept as one id in FILE beside the sessions
    # folder (as Schedules keeps its file), and the fallback when it is gone.
    # Only AskRoutes records it, and only for the owner's own lines (an
    # agent's or chi send's leave it): it is the owner's conversation.
    module LastAsk
      module_function

      # The address a thin client asks in place of an id.
      ADDRESS = "last"
      FILE = "last_ask.json"
      NOT_FOUND = "no session to ask as last: start one with POST /api/sessions"

      def path(state_dir:) = File.join(File.dirname(File.expand_path(state_dir)), FILE)

      # +session_id+ as the last one asked. Never raises: a write that
      # can't happen is logged, and the ask still answers.
      # @param asked_at [Time, nil] when the ask's request came in: #target
      #   follows a forward made since then. Another ask of the session
      #   already recorded never takes it back (they may answer out of order)
      # @param retried [Boolean] the ask found its own earlier turn, so a
      #   recorded time of that session stays
      def record(session_id, state_dir:, at: Time.now, asked_at: nil, retried: false)
        kept = entry(state_dir: state_dir)
        before = kept.asked_at if kept&.session_id == session_id
        asked_at = retried && before ? before : [before, asked_at].compact.max
        file = path(state_dir: state_dir)
        FileUtils.mkdir_p(File.dirname(file))
        data = { "session_id" => session_id, "at" => at.utc.iso8601(3), "asked_at" => asked_at&.utc&.iso8601(3) }.compact
        AtomicFile.write(file, JSON.generate(data), perm: 0o600)
      rescue StandardError => e
        Log.warn(:web, "last_ask_write_failed", session_id: session_id, msg: "#{e.class}: #{e.message}")
      end

      # What FILE holds. +asked_at+: Time; nil in an older chi web's.
      Entry = Data.define(:session_id, :asked_at)

      # @return [Entry, nil] nil when there is none, or the file is
      #   unreadable or holds no session id
      def entry(state_dir:)
        data = JSON.parse(File.read(path(state_dir: state_dir)))
        return nil unless data.is_a?(Hash) && Session.valid_id?(data["session_id"])

        Entry.new(session_id: data["session_id"], asked_at: (Time.iso8601(data["asked_at"].to_s) if data["asked_at"]))
      rescue SystemCallError, IOError, JSON::ParserError, ArgumentError
        nil
      end

      def recorded(state_dir:) = entry(state_dir: state_dir)&.session_id

      # The session `last` names: where the recorded one forwarded a message
      # since it was asked (#forwarded_to), else the recorded one, each only
      # while it can be asked (#there?); else #recent.
      # @param turn [String, nil] the ask's own turn id (a request_id's)
      # @param head [#call] id → InboxDelivery::Resolved (a send's chain walk)
      # @return [String, nil] nil: no session to ask
      def target(state_dir:, turn: nil, head: ->(id) { InboxDelivery::Head.resolve(:send, id, state_dir: state_dir) })
        kept = entry(state_dir: state_dir)
        to = kept && forwarded_to(kept, turn, state_dir: state_dir)
        [to, kept&.session_id].compact.find { |id| there?(id, state_dir: state_dir, head: head) } || recent(state_dir: state_dir)
      end

      # Whether an ask of +id+ can run: its file is there and it is not
      # archived with nothing continuing it (a continued one keeps its id:
      # the ask follows the chain to its newest link, a continue in flight
      # included).
      def there?(id, state_dir:, head:)
        return false unless Session.exist?(id, state_dir: state_dir)

        head.call(id).id != id || !ArchiveStore.archived?(Session.session_dir(id, state_dir: state_dir))
      rescue ArgumentError # degrade-ok: deleted while resolving: not there
        false
      end

      # Where +kept+'s session forwarded a message (LastForward) since it was
      # asked. None for a retry of a turn it ran already: the turn that
      # forwarded, sent to the target, would run there a second time.
      # @return [String, nil]
      def forwarded_to(kept, turn, state_dir:)
        sent = LastForward.read(state_dir: state_dir) if kept.asked_at
        return nil unless sent && sent.from == kept.session_id && sent.at >= kept.asked_at

        sent.to unless turn && ran?(kept.session_id, turn, state_dir: state_dir)
      end

      def ran?(id, turn, state_dir:)
        session = Session.load(id, state_dir: state_dir, messages: false)
        ReplyWait.known_turn?(session, session_dir: Session.session_dir(id, state_dir: state_dir), turn: turn)
      rescue ArgumentError # degrade-ok: gone or unreadable: it runs nothing
        false
      end

      # The newest of the owner's own sessions (Session.list: archived left
      # out, updated_at desc): not a chi scratch one, a delegate, one an
      # agent drives, a test run, or a broken one (#damaged: it can't run).
      # @return [String, nil]
      def recent(state_dir:)
        Session.list(state_dir: state_dir)
               .find { |s| !s.scratch && !s.delegate? && s.driver.nil? && !s.test_run && !s.damaged }&.id
      end
    end
  end
end
