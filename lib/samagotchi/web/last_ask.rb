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
    #
    # Beside it, for the next ask of `last` (AskAnswer): the question the
    # newest answer that went out asked (#heard), and what became of the last
    # KEYS_KEPT request_ids sent to `last` (#sent). No route serves the file.
    module LastAsk
      # One writer at a time: each write keeps what the others put there.
      LOCK = Mutex.new

      module_function

      # The address a thin client asks in place of an id.
      ADDRESS = "last"
      FILE = "last_ask.json"
      # How long a question that was spoken may be answered by the next ask:
      # later, its words are about something else.
      HEARD_SECONDS = 30 * 60
      KEYS_KEPT = 20
      NOT_FOUND = "no session to ask as last: start one with POST /api/sessions"

      def path(state_dir:) = File.join(File.dirname(File.expand_path(state_dir)), FILE)

      # +session_id+ as the last one asked. A new ask, so the question heard
      # before it (#heard) is no longer the newest thing. Never raises: a
      # write that can't happen is logged, and the ask still answers.
      # @param asked_at [Time, nil] when the ask's request came in: #target
      #   follows a forward made since then. Another ask of the session
      #   already recorded never takes it back (they may answer out of order)
      # @param retried [Boolean] the ask found its own earlier turn, so a
      #   recorded time of that session stays, and the question heard
      def record(session_id, state_dir:, at: Time.now, asked_at: nil, retried: false)
        update(state_dir: state_dir) do |data|
          kept = entry_of(data)
          before = kept.asked_at if kept&.session_id == session_id
          asked_at = retried && before ? before : [before, asked_at].compact.max
          { "session_id" => session_id, "at" => at.utc.iso8601(3), "asked_at" => asked_at&.utc&.iso8601(3),
            "heard" => (data["heard"] if retried), "keys" => data["keys"] }
        end
      end

      # A question an answer carried to the client, or nil for an answer
      # without one: what the client heard last.
      # @param question [String, nil] its id
      def hear(session_id, question, state_dir:, at: Time.now)
        update(state_dir: state_dir) do |data|
          data.merge("heard" => question && { "session" => session_id, "question" => question, "at" => at.utc.iso8601(3) })
        end
      end

      # +question+ can't be answered any more; a newer one heard stays.
      def unhear(question, state_dir:)
        update(state_dir: state_dir) { |data| data["heard"].is_a?(Hash) && data["heard"]["question"] == question ? data.except("heard") : data }
      end

      # +question+: the id of a question heard in +session+.
      Heard = Data.define(:session, :question)

      # @return [Heard, nil] nil: the newest answer asked nothing, or longer
      #   ago than HEARD_SECONDS
      def heard(state_dir:, now: Time.now)
        data = read(state_dir: state_dir)["heard"]
        return nil unless data.is_a?(Hash) && Session.valid_id?(data["session"]) && data["question"].is_a?(String)
        return nil unless (0..HEARD_SECONDS).cover?(now - Time.iso8601(data["at"].to_s))

        Heard.new(session: data["session"], question: data["question"])
      rescue ArgumentError # degrade-ok: no time to read: not heard
        nil
      end

      # What an ask of `last` with a request_id became: +session+ it went
      # to. Its words as the answer to +question+: +token+ waits for what
      # follows; +went+ true once the answer is in, false when it can't be
      # any more, nil before either is known. All nil for an ordinary ask.
      Sent = Data.define(:session, :question, :token, :went) do
        def initialize(session:, question: nil, token: nil, went: nil) = super
      end

      # Kept before the message goes out, so a retry after a lost reply finds
      # it. Nothing for an ask without a request_id.
      # @param turn [String, nil] the request_id's turn id
      # @param sent [Sent]
      def remember(turn, sent, state_dir:)
        return if turn.nil?

        update(state_dir: state_dir) do |data|
          keys = keys_of(data).except(turn).merge(turn => sent.to_h.compact)
          data.merge("keys" => keys.to_a.last(KEYS_KEPT).to_h)
        end
      end

      # @return [Sent, nil] nil: no ask of `last` had this request_id
      def sent(turn, state_dir:)
        kept = keys_of(read(state_dir: state_dir))[turn]
        return nil unless kept.is_a?(Hash) && Session.valid_id?(kept["session"])

        Sent.new(**Sent.members.to_h { |key| [key, kept[key.to_s]] })
      end

      def keys_of(data) = data["keys"].is_a?(Hash) ? data["keys"] : {}

      # FILE rewritten with what the block makes of it (a nil value leaves
      # its key out).
      def update(state_dir:)
        LOCK.synchronize do
          file = path(state_dir: state_dir)
          FileUtils.mkdir_p(File.dirname(file))
          AtomicFile.write(file, JSON.generate(yield(read(state_dir: state_dir)).compact), perm: 0o600)
        end
      rescue StandardError => e
        Log.warn(:web, "last_ask_write_failed", msg: "#{e.class}: #{e.message}")
      end

      # @return [Hash] {} for a missing or unreadable file
      def read(state_dir:)
        data = JSON.parse(File.read(path(state_dir: state_dir)))
        data.is_a?(Hash) ? data : {}
      rescue SystemCallError, IOError, JSON::ParserError
        {}
      end

      # What FILE holds. +asked_at+: Time; nil in an older chi web's.
      Entry = Data.define(:session_id, :asked_at)

      # @return [Entry, nil] nil when there is none, or the file is
      #   unreadable or holds no session id
      def entry(state_dir:) = entry_of(read(state_dir: state_dir))

      def entry_of(data)
        return nil unless Session.valid_id?(data["session_id"])

        Entry.new(session_id: data["session_id"], asked_at: (Time.iso8601(data["asked_at"].to_s) if data["asked_at"]))
      rescue ArgumentError
        nil
      end

      def recorded(state_dir:) = entry(state_dir: state_dir)&.session_id

      # The session `last` names. For a request_id sent to `last` before,
      # the session it went to then (#sent). Else where the recorded one forwarded a message
      # since it was asked (#forwarded_to), else the recorded one, each only
      # while it can be asked (#there?); else #recent.
      # @param turn [String, nil] the ask's own turn id (a request_id's)
      # @param head [#call] id → InboxDelivery::Resolved (a send's chain walk)
      # @return [String, nil] nil: no session to ask
      def target(state_dir:, turn: nil, head: ->(id) { InboxDelivery::Head.resolve(:send, id, state_dir: state_dir) })
        kept = entry(state_dir: state_dir)
        to = kept && forwarded_to(kept, turn, state_dir: state_dir)
        [(sent(turn, state_dir: state_dir)&.session if turn), to, kept&.session_id].compact.find { |id| there?(id, state_dir: state_dir, head: head) } || recent(state_dir: state_dir)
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
