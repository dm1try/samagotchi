# frozen_string_literal: true

require_relative "../tool_names"
require_relative "peers"

module Samagotchi
  module Tools
    # Pass the owner's own message on to the session or project it is for
    # (docs/sessions.md, Forwarding). The words are the owner's, read from the
    # turn and the saved conversation; the model only picks where they go and
    # may add one line, labelled as its own. They run there as a turn of their
    # own from forward:<this id8> (ClientId::FORWARD_PREFIX), under a header
    # that says so (Steer::FORWARD_HEADER). Nothing is waited for.
    class Forward
      NAME = ToolNames::Forward::NAME
      # The most messages one turn sends on.
      MAX = 3
      NOTE_MAX = 300
      THIS = "this"
      PREVIOUS = "previous"
      BOTH = "both"
      MESSAGES = [THIS, PREVIOUS, BOTH].freeze

      # A refusal; its message is the "Error: …" line's text.
      class Refused < StandardError; end

      NO_MESSAGE = "forward sends your user's own message, and this turn has none; use ask_session or send_note"
      NO_PREVIOUS = "your user has no earlier message in this session"
      UNCLEAR = "what came just before isn't one whole message of your user's, so it isn't sure which words they mean; " \
                "ask them to write the message again"
      NO_TARGET = "give the session (list_sessions shows them) or the project (list_projects shows them)"
      TWO_TARGETS = "give a session or a project, not both"
      TOO_MANY = "#{MAX} messages were forwarded in this turn already, the most one turn may send; ask your user".freeze
      STOPPED = "is stopped by your user. Ask them; after their yes call forward again with start: true and " \
                "message: \"previous\""
      NOTE_LABEL = "Note from that session's model:"
      LOOK_FIRST = "Don't forward it again before you looked in that session"
      # A session of a project's used since then is named beside a new one.
      RECENT_DAYS = 7
      # How much of what was sent the result quotes.
      QUOTE_MAX = 80
      NO_REPLY = "Nothing comes back here: tell your user where it went."
      # Their thin client goes on waiting there (ForwardedTurn.followable).
      REPLY_NEXT = "Your user hears its answer next: say in a few words only where it went."

      # How many messages a turn sent on. One per Engine: its tools run one
      # at a time, and a new turn's id starts it anew.
      class Count
        def initialize
          @turn_id = nil
          @sent = 0
        end

        def sent(turn_id) = turn_id == @turn_id ? @sent : 0

        def add(turn_id)
          @sent = sent(turn_id) + 1
          @turn_id = turn_id
        end
      end

      # What goes out: the owner's words, the line a list shows for them, how
      # each message starts (the result says it, so a wrong pick is seen) and
      # the images that stay here.
      Words = Data.define(:text, :first_line, :quote, :images)

      def self.name = NAME

      # @param session [String, nil] the target session: an id or a prefix
      # @param project [String, nil] or a project, as list_projects shows it:
      #   a new session there
      # @param note [String, nil] one line of the model's own
      # @param message [String, nil] which of the owner's: MESSAGES
      # @param start [Boolean] start a session its user stopped
      # @param peers [Peers, nil]
      # @param turn [TurnContext, nil] the call's turn
      # @return [String]
      def self.call(_content = nil, session: nil, project: nil, note: nil, message: nil, start: false, peers: nil, turn: nil)
        return "Error: this session's id is not known here" unless peers&.session_id

        load_backend
        new(peers, turn).run(session: session.to_s.strip, project: project.to_s.strip, note: note.to_s, message: message.to_s.strip,
                             start: start)
      end

      # Loaded on the first call, as ask_session's.
      def self.load_backend
        require_relative "../archive_store"
        require_relative "../client_id"
        require_relative "../forwarded_turn"
        require_relative "../image_store"
        require_relative "../last_forward"
        require_relative "../message_time"
        require_relative "../owner_prompt"
        require_relative "../paths"
        require_relative "../pending_question"
        require_relative "../projects"
        require_relative "../question_desk"
        require_relative "../session"
        require_relative "../session_inbox"
        require_relative "../session_manager"
        require_relative "../speaker"
        require_relative "list_projects"
      end

      def initialize(peers, turn)
        @peers = peers
        @turn = turn
        @state_dir = peers.state_dir || Session.default_state_dir
      end

      def run(session:, project:, note:, message:, start:)
        words = words_of(message, note)
        raise Refused, NO_TARGET if session.empty? && project.empty?
        raise Refused, TWO_TARGETS unless session.empty? || project.empty?
        raise Refused, TOO_MANY if @peers.forward_count.sent(@turn.id) >= MAX
        raise Refused, "the message was not sent (this turn was canceled)" if @peers.cancelled?

        line = project.empty? ? to_session(session, words, start) : to_project(project, words)
        [line, reply_line, images_line(words.images)].compact.join(" ")
      rescue SessionManager::OwnedByTUI => e
        "Error: #{e.is_a?(SessionManager::ScratchSession) ? e.message : "a one-turn chi run holds that session now; it can't take a message"}"
      rescue Session::NotFound => e
        "Error: #{e.message} (list_sessions shows them)"
      rescue Refused, ArgumentError => e # AmbiguousId, a file that won't load, MissingModel, NoteRejected (16 KiB)
        "Error: #{e.message}"
      end

      private

      # The owner's words (+message+: which), with the model's +note+ last.
      # Only the owner's own turn has any: a continue of theirs has only the
      # earlier ones.
      def words_of(message, note)
        message = THIS if message.empty?
        raise Refused, "message is this, previous or both, not #{message.inspect[0, 40]}" unless MESSAGES.include?(message)
        raise Refused, NO_MESSAGE unless typed_by_owner?(@turn&.origin&.client_id)

        picked = []
        picked << previous if message != THIS
        picked << this if message != PREVIOUS
        images = picked.sum { |one| one[:images] }
        if picked.all? { |one| ImageRef.no_words?(one[:text]) }
          raise Refused, "that message has no text#{" (#{count(images, "image")})" if images.positive?}, and forward carries text only"
        end

        text = picked.size == 1 ? picked.first[:text] : picked.map { |one| "#{sent_at(one[:at])}\n#{one[:text]}" }.join("\n\n")
        text = [text, note_line(note)].compact.join("\n\n")
        Words.new(text: SessionInbox.checked_text(text, noun: "message"), images: images,
                  quote: picked.map { |one| quote(one[:text]) }.join(", "), first_line: picked.first[:text].strip.lines.first.to_s.strip)
      end

      def this
        raise Refused, NO_MESSAGE if @turn.prompt.nil?

        { text: @turn.prompt, at: @turn.wall && MessageTime.iso(@turn.wall), images: @turn.image_count }
      end

      # What the owner means by "it": the message that opened the turn just
      # before, theirs or one forwarded here (their words too). Anything else
      # of a person's after it makes that a guess: refused.
      def previous
        found = before_this_turn.reverse_each.find { |message| Speaker.turn_opening?(message) || persons_line?(message) }
        raise Refused, NO_PREVIOUS if found.nil?
        raise Refused, UNCLEAR unless owners_message?(found)

        { text: found[:content].to_s, at: MessageTime.of(found), images: Array(found[:images]).size }
      end

      # The saved conversation without the running turn's messages (a continued
      # turn's are in it).
      def before_this_turn
        messages = @turn.session.messages
        opening = messages.rindex { |message| message[:turn_id] == @turn.id && Speaker.turn_opening?(message) }
        opening ? messages[0...opening] : messages
      end

      # A line a person or another sender added to a running turn; a child's
      # report and a plugin's are not one.
      def persons_line?(message)
        (Speaker.input?(message) || Speaker.steer?(message)) && message[:source].to_s != Speaker::DELEGATE_REPORT &&
          !%i[plugin chi].include?(Speaker.of(message))
      end

      # A turn's opening in the owner's words: typed (an older chi saved it
      # without a client id) or forwarded here.
      def owners_message?(message)
        from = message[:client_id]
        return true if ClientId.forward?(from)

        Speaker.of(message) == :owner && OwnerPrompt.message?(message) && !message[:verify] && (from.nil? || typed_by_owner?(from))
      end

      # Whether the owner wrote a line from +client_id+: theirs, and not the
      # words of a page's button.
      def typed_by_owner?(client_id) = ClientId.owner?(client_id) && !ClientId.button?(client_id)

      def sent_at(time)
        clock = MessageTime.clock(time)
        clock ? "Sent #{clock}:" : "Sent:"
      end

      def note_line(note)
        line = note.gsub(/\s+/, " ").strip
        return nil if line.empty?
        raise Refused, "the note is #{line.length} characters; the limit is #{NOTE_MAX}" if line.length > NOTE_MAX

        "#{NOTE_LABEL} #{line}"
      end

      def to_session(given, words, start)
        id = target(given)
        started = start_stopped(id, start)
        result = deliver(id, words)
        sent!(id, result.enqueued_id) if result.accepted?
        sent!(id, nil) if result.arrival_unknown?
        raise Refused, undelivered(id, result, started) unless result.accepted?

        "Forwarded your user's message (#{words.quote}) to session #{id[0, 8]} (#{folder_name(id)}): #{when_it_runs(id, result)}."
      end

      # The message, with what the surface it came from can show, so the
      # answer fits it. A worker that can't vouch for that gets the message
      # without it: sent once more, surely not in before, and under the same
      # id, so it can't run twice.
      # @return [SessionManager::DeliverResult]
      def deliver(id, words)
        sending = lambda do |**more|
          SessionManager.deliver_turn(id, prompt: words.text, client_id: client_id, delivery: Delivery::QUEUE,
                                          follow: true, state_dir: @state_dir, **more)
        end
        return sending.call unless @turn.reply_for

        enqueued_id = SessionInbox.new_enqueued_id
        result = sending.call(enqueued_id: enqueued_id, anchors: { reply_for: @turn.reply_for })
        result.unvouched? ? sending.call(enqueued_id: enqueued_id) : result
      end

      # The chain's newest link from +given+, never this session.
      def target(given)
        id = Session.resolve!(given, state_dir: @state_dir)
        Session.load(id, state_dir: @state_dir, messages: false)
        raise Refused, "#{id[0, 8]} is this session; forward is for other sessions" if id == @peers.session_id

        head = InboxDelivery::Head.resolve(:send, id, state_dir: @state_dir)
        raise Refused, "#{id[0, 8]} was continued into this session; forward is for other sessions" if head.id == @peers.session_id
        raise Refused, "session #{id[0, 8]}: refused: #{head.continuing_refusal}" if head.continuing?

        head.id
      end

      # An archived session is never started from here; one its user stopped
      # only with +start+ (their yes).
      # @return [Boolean] whether it was started
      def start_stopped(id, start)
        if ArchiveStore.archived?(Session.session_dir(id, state_dir: @state_dir))
          archived = SessionManager::DeliverResult.new(status: :refused, ack: SessionManager::DeliverResult::ARCHIVED)
          raise Refused, undelivered(id, archived, false)
        end
        return false unless Session.stopped_marker?(id, state_dir: @state_dir)
        raise Refused, "session #{id[0, 8]} #{STOPPED}" unless start

        SessionManager.restart_session(id, state_dir: @state_dir, start_stopped: true)
        true
      rescue SessionManager::RestartRefused => e
        raise Refused, "#{e.message}; nothing was sent"
      rescue SystemCallError => e
        raise Refused, "session #{id[0, 8]} could not be started: #{e.message}; nothing was sent"
      end

      def undelivered(id, result, started)
        return "session #{id[0, 8]} #{STOPPED}" if result.stopped?

        how = ". #{LOOK_FIRST} (#{SessionManager::Arrival::LIST_SESSIONS})" if result.arrival_unknown?
        "session #{id[0, 8]}: #{result.refusal_text}#{how}#{"; it is no longer stopped" if started}"
      end

      # Only what the delivery's answer says: an input file's says nothing of
      # when.
      def when_it_runs(id, result)
        return "it waits there until that session takes it" if result.delivery.nil?
        return "a turn starts there now" unless Delivery.queue?(result.delivery)

        question = PendingQuestion.from_file(Session.load(id, state_dir: @state_dir, messages: false).pending_question)
        # A step-limit question holds nothing: a new message drops it.
        return "it runs there after the turn that is running" if question&.id.nil? || question.kind.to_s == QuestionDesk::CONTINUE_KIND

        "that session waits on a question for your user: the message runs after it is answered"
      end

      def folder_name(id)
        session = Session.load(id, state_dir: @state_dir, messages: false)
        Projects.one_line(File.basename((session.project_root || session.working_directory).to_s))
      end

      def to_project(given, words)
        entries, = ListProjects.session_entries(@peers)
        row = ListProjects.find_project(ListProjects.project_rows(@peers, entries: entries), given)
        raise Refused, row.delete_prefix("Error: ") if row.is_a?(String)

        session = SessionManager.spawn_session(prompt: words.text, client_id: client_id, working_directory: row[:root],
                                               preview: words.first_line, without_cli_model: true, state_dir: @state_dir,
                                               **{ reply_for: @turn.reply_for }.compact)
        sent!(session.id, session.first_turn_id)
        "Started session #{session.id[0, 8]} in #{Projects.one_line(Paths.tilde(row[:root]))} with your user's message (#{words.quote}).#{also_there(entries, row)}"
      rescue SystemCallError => e
        raise Refused, "the session could not be started: #{e.message}"
      end

      # The newest session the project has already, when the owner may have
      # meant it: of the last days, or one they stopped.
      def also_there(entries, row)
        since = Time.now - (RECENT_DAYS * 86_400)
        entries.each do |entry|
          next if entry[:root] != row[:root] || entry[:id] == @peers.session_id

          stopped = Session.stopped_marker?(entry[:id], state_dir: @state_dir)
          next unless stopped || Time.iso8601(entry[:updated_at].to_s) >= since

          return " That project also has session #{entry[:id][0, 8]} (#{stopped ? "stopped by your user" : "used in the last #{RECENT_DAYS} days"})."
        end
        nil
      rescue ArgumentError # degrade-ok: an odd time in a session file only loses this hint
        nil
      end

      # How +text+ starts, on one line.
      def quote(text)
        line = Projects.one_line(text.gsub(/\s+/, " "))
        "\"#{line.length > QUOTE_MAX ? "#{line[0, QUOTE_MAX - 1].rstrip}…" : line}\""
      end

      def client_id = ClientId.forward(@peers.session_id)

      # +id+ got the message, as its turn +turn+ (nil: it isn't known that it
      # arrived): it counts toward MAX, a wait for this turn can go on there
      # (ForwardedTurn), and a thin client's `last` does.
      def sent!(id, turn)
        @peers.forward_count.add(@turn.id)
        ForwardedTurn.record(session_dir, @turn.origin.enqueued_id, to: id, to_turn: turn)
        LastForward.record(from: @peers.session_id, to: id, state_dir: @state_dir)
      end

      def reply_line = @turn.reply_for && ForwardedTurn.followable(session_dir, @turn.origin.enqueued_id) ? REPLY_NEXT : NO_REPLY

      def session_dir = Session.session_dir(@peers.session_id, state_dir: @state_dir)

      def images_line(images)
        "#{count(images, "image")} #{images == 1 ? "was" : "were"} not sent: forward carries text only." if images.positive?
      end

      def count(number, noun) = "#{number} #{noun}#{"s" unless number == 1}"
    end
  end
end
