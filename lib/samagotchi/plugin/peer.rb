# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "securerandom"
require "tempfile"
require "time"
require_relative "../config"
require_relative "../paths"
require_relative "../session"
require_relative "../session_paths"
require_relative "../peer_exchanges"
require_relative "../peer_mailbox"
require_relative "../peer_note"
require_relative "../peer_presence"
require_relative "peer_pairing"
require_relative "peer_start"
require_relative "peer_start_hook"

module Samagotchi
  module Plugin
    # The base of the peer bundles' plugins (claude-peer, codex-peer;
    # docs/bundles.md, docs/peers.md): a live link between a chi session and
    # another agent's session the user works with. The peer pairs (its
    # chi-peer skill, scripts/pair: `chi peer pair NAME <id> --address …`):
    # the pairing's address says where to send (a subclass's #check_hint!).
    # Its answers come back as messages in the session's mailbox (`chi peer
    # say`), which the worker takes as the peer's notes (chi.peer NAME,
    # WorkerInbound#absorb_mail). A note too long to hold its text points at
    # the `<peer>_read` tool, declared here.
    #
    # The `<peer>_send` tool sends a part of the work (a plan step, a diff, a
    # finding): a header, `chi <id> · <kind> · <title>`, a `ref: <send id>`
    # line (.send_id: the peer's answer echoes it as `re`), then a short
    # part inline, or a long one's file under the bundle's data dir
    # (sessions/<id>/, removed with the session), named in the message
    # (`payload: <path>`). The tool's row carries the same id as a `peer`
    # ref (derived from the call's args and its run's tool id, so it is
    # there before the call runs: also on a send that then didn't happen;
    # an equal resend is a run of its own, so an id of its own). The tool is declared whether or not the peer is
    # paired, so pairing never changes the tools (no prompt rebuild); without
    # a paired peer it fails with how to pair.
    #
    # The `/<peer>` command (anytime) lets the user send without the model:
    # alone it is a status card; `validate|context <text>` sends the text as
    # it is, titled by its first line; `last` sends the model's last completed
    # answer as context (mid-turn, a worker's ctx.messages holds the running
    # turn's partial text, so the before_turn and after_turn hooks keep what
    # was completed); `install-skill` shows a card with the peer's chi-peer
    # skill's target and an Install action (`--yes`), the card being the
    # user's consent: the copy happens in-process, where no guardrail sees
    # it. The skill is the bundle's scripts/chi-peer-SKILL.md, with the
    # installed scripts/pair path and the payload folder written in.
    #
    # In the web, selecting text offers "Confirm with <peer>"
    # (chi.annotation): it fills the composer with `/<peer> validate` and the
    # quote. Such a text is titled by its first quoted line, not the quote's
    # `From your thinking:` label.
    #
    # A continue copies the pairing to the new link (PeerContinue): the
    # peer does nothing. chi's next send names the new id in its header, and
    # a say to the old id goes to the new link (SessionAccess::Local
    # #peer_say), its line naming it.
    #
    # A subclass (the bundle's Plugin) sets the strings, as constants: PEER
    # (its mailbox name: "claude"), BUNDLE, NAME (the peer, as the model and
    # user call it: "Claude", PeerMailbox.label of PEER), APP (its product:
    # "Claude Code"), COMMAND ("/claude"), TOOL, READ_TOOL, TOOL_DESCRIPTION,
    # TOOL_PARAMS, USAGE, STATUS_CARD, SKILL_CARD, CHECKED_ON, SCRIPTS_DIRS
    # (beside the bundle's own file), LEGACY_INBOX and LEGACY_OUTBOX (the
    # context sources an older bundle paired through: the status card's
    # "paired the old way" line only; remove after the next release), and the transport, as the hooks
    # below that raise NotImplementedError. Its constants are read as
    # self.class::X: a bare name here would find only this class's.
    # A subclass may also override INLINE_CHARS, send_label, sent_words,
    # status_extra_lines and follow_up to describe its delivery.
    class Peer
      include PeerPairing
      include PeerStart
      include PeerStartHook

      KINDS = %w[validate context question].freeze
      # A part up to this long goes inline: the peer reads it with no file
      # access.
      INLINE_CHARS = 4_000
      # A part longer than this is refused (a send is a part, not a session).
      MAX_CHARS = 200_000
      TITLE_CHARS = 80
      SLUG_CHARS = 40
      LAST_SEND = "last-send.json"
      SKILL_FILE = "chi-peer-SKILL.md"
      PAIR_PLACEHOLDER = "__CHI_PEER_PAIR__"
      # scripts/pair-remote's path (claude-peer's skill: the SSH pairing).
      PAIR_REMOTE_PLACEHOLDER = "__CHI_PEER_PAIR_REMOTE__"
      PAYLOADS_PLACEHOLDER = "__CHI_PEER_PAYLOADS__"
      DIFF_LINES = 20
      # The <peer>_read tool's page, at most (its output's cap, as context_read's).
      READ_DEFAULT_CHARS = 10_000
      READ_MIN_CHARS = 2_000
      # The label line a web quote starts with (annotations.js sourceLabel).
      QUOTE_LABEL = /\AFrom (?:your thinking|your earlier step|the .+ call|my earlier message):\z/

      # A pairing the model sends to after this many minutes with no
      # exchange is dormant (#quiet_check!); 0 turns the ask off.
      QUIET_KEY = "peer.quiet_minutes"
      QUIET_DEFAULT = 30
      # The dormant send's question's options; Send spends (a parent agent
      # can't answer it: Guardrails::ParentPolicy).
      SEND = "Send"
      DONT_SEND = "Don't send"

      # What a dormant pairing's refusal, question and card line say, so
      # nobody pairs again to cure it (#still_paired).
      STILL_PAIRED = "still paired"

      # A send that didn't happen; the message says why, for the model or the user.
      class SendError < StandardError; end

      # The time now (#quiet_check!'s clock): specs set it.
      attr_writer :clock

      def initialize(_settings = {})
        @lock = Mutex.new
        # The running turn's history before it (nil between turns), and the
        # last completed answer this process saw.
        @before_turn = nil
        @last_answer = nil
        # The user said "Don't send" to a dormant send in the running turn:
        # its retries are refused without asking again, until the next turn.
        @declined = false
        @clock = -> { Time.now }
      end

      # A send's id, from what the caller gave (before the title is cut):
      # `s-` and 6 hex of SHA-256 over +kind+, +title+, +text+ and +salt+,
      # the send's own: the tool's run id (its row's ref is computed before
      # the call runs, so from the args and the run, ctx.tool_id), a random
      # one for a /<peer> command's. A nil +salt+ is the id over the three
      # alone, what a send before 0.181.0 got (and a run with no id): its
      # log and answers still name it. The peer's answer names it (`re`).
      def self.send_id(kind, title, text, salt = nil)
        parts = salt.nil? ? [kind, title, text] : [kind, title, text, salt.to_s]
        "s-#{Digest::SHA256.hexdigest(parts.join("\0"))[0, 6]}"
      end

      def register(chi)
        peer = self.class
        unless peer.const_defined?(:PEER) && peer.const_defined?(:READ_TOOL)
          raise ArgumentError, "chi.peer_source is gone: upgrade this bundle " \
                              "(chi bundle install #{peer::BUNDLE} --force)"
        end
        # Two args: the run's tool id salts the send id, the same one the
        # block's deliver gets (ctx.tool_id).
        refs = lambda do |args, tool_id = nil|
          id = Peer.send_id(args["kind"].to_s, args["title"].to_s, args["text"].to_s, tool_id)
          [{ kind: "peer", target: { id: id }, label: "#{peer::NAME} · #{args["kind"].to_s[0, 40]}" }]
        end
        chi.tool peer::TOOL, peer::TOOL_DESCRIPTION, params: peer::TOOL_PARAMS, label: send_label,
                                                     preview: ->(args) { "#{args["kind"]}: #{args["title"]}" },
                                                     refs: refs do |args, ctx|
          sent = deliver(ctx, kind: args["kind"].to_s, title: args["title"].to_s, text: args["text"].to_s,
                              salt: ctx.tool_id)
          "#{sent}. #{follow_up(args["kind"].to_s)}"
        rescue SendError => e
          "Error: #{e.message}"
        end
        chi.command peer::COMMAND, command_description, anytime: true do |args, ctx|
          run_command(args.to_s.strip, ctx)
        end
        chi.tool peer::READ_TOOL, read_description, params: READ_PARAMS, label: "read #{peer::NAME}'s message",
                                                     preview: ->(args) { "##{args["serial"]}" } do |args, ctx|
          read_message(ctx, args)
        end
        chi.annotation "Confirm with #{peer::NAME}", command: "#{peer::COMMAND} validate"
        # Its messages in the mailbox are this peer's: its notes, its wake
        # budget and lines (peer.turns).
        chi.peer peer::PEER
        # A /<peer> pair wait that ran out (the worker's PeerWaitExpiry):
        # one line, between turns.
        chi.on(:peer_wait_ended) do |event, ctx|
          next unless event[:peer].to_s == peer::PEER

          ctx.notify("No #{peer::APP} session came in #{event[:minutes] || 10} min; #{peer::COMMAND} pair to wait again.")
        end
        chi.on(:before_turn) do |event|
          @lock.synchronize do
            @before_turn = Array(event[:messages])
            @declined = false
          end
        end
        chi.on(:after_turn) do |event|
          answer = completed_answer(event[:messages]) if event[:status].to_s == "completed"
          @lock.synchronize do
            @before_turn = nil
            @last_answer = answer if answer
          end
        end
      end

      # Sends +text+ to the paired peer: the header, the `ref:` line
      # (.send_id of the args as given and +salt+: the tool row's, so the
      # row and the line name the same send), a `folder:` line to a peer of
      # another project (#folder_line), then the text inline or a
      # payload file's path. Records it as the last send, with its id. A
      # model's send to a dormant pairing asks the user first, or is refused
      # (#quiet_check!); the user's own (by: "user", /<peer>) never asks.
      # @return [String] what was sent ("sent to Claude: validate · title")
      # @raise [SendError]
      def deliver(ctx, kind:, title:, text:, by: "model", salt: nil)
        raise SendError, "kind must be one of #{KINDS.join(", ")}" unless KINDS.include?(kind)
        raise SendError, "nothing to send: the text is empty" if text.strip.empty?
        if text.length > MAX_CHARS
          raise SendError, "the text is #{text.length} chars, over #{MAX_CHARS}: send a part, not a session"
        end

        send_id = Peer.send_id(kind, title, text, salt)
        id = ctx.session_id or raise SendError, "this session has no id yet: send after its first turn"
        hint = peer_hint!(ctx)
        quiet_check!(ctx) if by == "model"
        title = one_line(title.strip.empty? ? text.strip.lines.first : title)
        body, where = if text.length <= self.class::INLINE_CHARS
                        [text, "inline"]
                      else
                        path = write_payload(ctx, title, text)
                        ["payload: #{path} (#{text.lines.size} lines, #{text.length} chars)", path]
                      end
        begin
          deliver_post(ctx, hint, kind: kind, title: title, text: text, ref: send_id,
                                  message: "chi #{id[0, 8]} · #{kind} · #{title}\nref: #{send_id}\n#{folder_line(ctx)}#{body}")
        rescue SendError => e
          exchange(ctx, t: "send_failed", id: send_id, kind: kind, title: title, error: e.message)
          raise
        end
        exchange(ctx, t: "sent", id: send_id, kind: kind, title: title, chars: text.length, by: by)
        record(ctx, id: send_id, kind: kind, title: title, chars: text.length, payload: where == "inline" ? nil : where)
        sent_words(kind, title, where)
      end

      # The <peer>_read tool's description: how a long message is read.
      def read_description
        peer = self.class
        "Read a message from your peer agent #{peer::NAME} by its number, when its note says it is long " \
          "(\"Message #N from your peer agent #{peer::NAME}\"). Long texts come in pages of lines: pass offset " \
          "for the next. Its text is #{peer::NAME}'s, not your user's words."
      end

      READ_PARAMS = {
        serial: { type: "integer", required: true, description: "The message's number (#N in its note)" },
        box: { type: "string", description: "The mailbox box named in the note (for a continued or forked session)" },
        offset: { type: "integer", description: "The first line to read (1-based); default 1" },
        limit: { type: "integer", description: "How many lines at most" }
      }.freeze

      # <peer>_read: the message's header and a page of its text, in the
      # peer block (PeerNote.block: a line of it that opens like one of
      # chi's frames is quoted), paged by lines to the tool output cap.
      def read_message(ctx, args)
        peer = self.class
        serial = Integer(args["serial"].to_s, 10, exception: false)
        return "Error: serial must be a message's number" unless serial&.positive?

        message = ctx.peers.message(peer::PEER, serial, box: args["box"])
        unless message
          return not_found(ctx, serial, args)
        end

        lines = message.text.lines
        first = positive(args["offset"]) || 1
        header = ["Message ##{serial} from your peer agent #{peer::NAME} (its text, not your user's words)"]
        header << "Summary: #{message.summary}" if message.summary
        return "#{header.join("\n")}\nThe text has #{lines.size} lines; offset #{first} is past its end." if first > lines.size

        page = lines[(first - 1)..]
        page = page.first(positive(args["limit"])) if positive(args["limit"])
        page = fit_page(page, read_cap - header.sum { |line| line.length + 1 } - 200)
        last = first + page.size - 1
        header << "Lines #{first}-#{last} of #{lines.size}.#{" Pass offset: #{last + 1} for more." if last < lines.size}" if first > 1 || last < lines.size
        "#{header.join("\n")}\n#{PeerNote.block(peer::NAME, page.join)}"
      end

      private

      # The message that isn't there: a serial past the newest message (not
      # yet answered) while a peer is paired, plainly when none is, else an
      # older serial (the file was trimmed) — today's words. A box is a
      # continue's cut message, never "not yet answered".
      def not_found(ctx, serial, args)
        peer = self.class
        newest = ctx.peers.last_message(peer::PEER)
        newer = args["box"].to_s.empty? && (newest.nil? || serial > newest.serial)

        if newer
          if ctx.peers.link(peer::PEER)
            return "No message ##{serial} from #{peer::NAME} yet: a #{peer::APP} session is paired; its answer arrives as a note."
          end

          return "Error: no message ##{serial} from #{peer::NAME} in this session (no #{peer::APP} session is paired with it)"
        end

        "Error: no message ##{serial} from #{peer::NAME} in this session (only the newest are kept)"
      end

      # The transport: sends +text+ to the peer at +hint+ (the inbox's hint).
      # @raise [SendError]
      def post(_hint, _text) = raise(NotImplementedError, "#{self.class} must define #post")

      def deliver_post(_ctx, hint, kind:, title:, text:, ref:, message:)
        post(hint, message)
      end

      # Raises SendError when +hint+ isn't an inbox hint this transport takes.
      def check_hint!(_hint) = raise(NotImplementedError, "#{self.class} must define #check_hint!")

      # The status card's lines for a paired peer at +hint+.
      def paired_lines(_hint) = raise(NotImplementedError, "#{self.class} must define #paired_lines")

      # The status card's last line: how sends go and what they were checked on.
      def transport_line = raise(NotImplementedError, "#{self.class} must define #transport_line")

      def command_description
        peer = self.class
        "the paired #{peer::APP} session: status; pair, unpair: pair with one here or " \
          "wait for one; start: open one in kitty; validate|context <text>, last: send to it; install-skill: install " \
          "#{peer::NAME}'s chi-peer skill"
      end

      # "folder: <this session's folder>\n" for a peer of another project
      # (its paths are read there), else "".
      def folder_line(ctx)
        name = self.class::PEER
        far = PeerPresence.paired_elsewhere(name, ctx.peers.link(name), cwd: ctx.cwd, state_dir: ctx.session_state_dir)
        far ? "folder: #{ctx.cwd}\n" : ""
      end

      def send_label = "sent to #{self.class::NAME}"

      def sent_words(kind, title, where)
        "sent to #{self.class::NAME}: #{kind} · #{title}#{" (the text in #{where})" unless where == "inline"}"
      end

      def status_extra_lines(_ctx) = []

      # The peer's config folder, where its skills go.
      def peer_dir = raise(NotImplementedError, "#{self.class} must define #peer_dir")

      # The skill card's last paragraph: what the peer's settings need.
      def setup_paragraph(_ctx) = raise(NotImplementedError, "#{self.class} must define #setup_paragraph")

      # The installed card's next step, after the skill's path.
      def installed_line(_short) = "In #{self.class::APP}, say \"pair with chi\" (or type #{self.class::COMMAND} pair here first)."

      # More placeholders the installed skill fills in: {placeholder => text}.
      def skill_substitutions(_ctx) = {}

      # What the transport needs once the skill is written (codex-peer: its
      # sandbox's writable root).
      def skill_installed(_ctx) = nil

      def run_command(args, ctx)
        verb = args.split(/\s+/, 2).first
        # The rest as typed: a pasted selection keeps its lines.
        rest = args.sub(/\A\S+\s*/, "")
        case verb
        when nil then status(ctx)
        when "validate", "context" then rest.strip.empty? ? self.class::USAGE : send_text(ctx, verb, rest)
        when "last" then rest.empty? ? send_last(ctx) : self.class::USAGE
        when "install-skill" then install_skill(ctx, yes: rest == "--yes")
        when "install-hook" then install_hook(ctx, yes: rest.strip == "--yes")
        when "pair", "show", "unpair" then pairing_verb(verb, rest.strip, ctx)
        when "start" then rest.strip.empty? ? start_here(ctx) : self.class::USAGE
        else extra_command(verb, rest.strip, ctx) || self.class::USAGE
        end
      end

      # A subclass's own verb (claude-peer's install-hook); nil: not one.
      def extra_command(_verb, _rest, _ctx) = nil

      def send_text(ctx, kind, text)
        sent = deliver(ctx, kind: kind, title: text_title(text), text: text, by: "user", salt: command_salt)
        command_send_result(sent, kind, last: false)
      rescue SendError => e
        "#{self.class::COMMAND}: #{e.message}"
      end

      # A /<peer> command send's salt (.send_id): it has no tool row to agree
      # with, so a random one keeps an equal resend's id its own.
      def command_salt = SecureRandom.hex(4)

      # A typed text's title: its first line, past a web quote's label line
      # (`From your thinking:`) and the `> ` of a quoted line.
      def text_title(text)
        lines = text.strip.lines.map(&:strip).reject { |line| line.match?(QUOTE_LABEL) }
        lines.map { |line| line.sub(/\A>\s*/, "") }.find { |line| !line.empty? }.to_s
      end

      def send_last(ctx)
        answer, before = @lock.synchronize { [@last_answer, @before_turn] }
        answer ||= completed_answer(before || ctx.messages)
        command = self.class::COMMAND
        return "#{command} last: no completed answer to send yet (the last turn has none); #{command} context <text> sends a text" unless answer

        sent = deliver(ctx, kind: "context", title: "chi's last answer: #{answer.strip.lines.first}", text: answer, by: "user",
                            salt: command_salt)
        command_send_result(sent, "context", last: true)
      rescue SendError => e
        "#{command}: #{e.message}"
      end

      def command_send_result(sent, _kind, last:)
        last ? sent : "#{sent}; #{self.class::NAME}'s answer comes as a message with its text"
      end

      # The answer a completed turn left: the history's last message when it
      # is the model's (a cancelled, failed or empty turn ends in a turn note),
      # after any notes that joined between turns; its thinking left out.
      def completed_answer(messages)
        last = Array(messages).reverse.find { |message| !(role(message) == "system" && kind(message) != "turn_note") }
        return nil unless last && role(last) == "model" && !field(last, :interrupted) && !field(last, :tool_calls)

        text = field(last, :content)
        text = text.filter_map { |part| field(part, :text) if part.is_a?(Hash) }.join("\n") if text.is_a?(Array)
        text = text.to_s.gsub(%r{<think>.*?</think>}m, "").strip
        text.empty? ? nil : text
      end

      # The session's attached sources; none when they can't be read (a new
      # session not saved yet; a corrupt session file). Only the status
      # card's "paired the old way" line reads them (LEGACY_INBOX, LEGACY_OUTBOX).
      def sources(ctx)
        ctx.context.list
      rescue ArgumentError, SystemCallError
        []
      end

      # Whether an older bundle's pairing (its LEGACY_INBOX or LEGACY_OUTBOX
      # context source) is attached.
      def paired_the_old_way?(ctx)
        old = [self.class::LEGACY_INBOX, self.class::LEGACY_OUTBOX]
        sources(ctx).any? { |source| old.include?(source[:name]) }
      end

      def positive(value)
        number = Integer(value.to_s, 10, exception: false)
        number if number&.positive?
      end

      # The tool output cap a <peer>_read page fits (max_tool_output_chars).
      def read_cap
        value = Config.get("max_tool_output_chars").to_i
        [value.positive? ? value : READ_DEFAULT_CHARS, READ_MIN_CHARS].max
      end

      # The lines of +page+ that fit in +room+ characters, at least one
      # (cut to the room when one line is over it).
      def fit_page(page, room)
        room = [room, 200].max
        kept = []
        used = 0
        page.each do |line|
          break if used + line.length > room && kept.any?

          kept << (line.length > room ? line[0, room] : line)
          used += line.length
        end
        kept
      end

      def role(message) = field(message, :role).to_s
      def kind(message) = field(message, :kind).to_s
      def field(hash, key) = hash.is_a?(Hash) ? hash[key] || hash[key.to_s] : nil

      # Where the paired peer takes sends: the pairing's address
      # (ctx.peers.link), checked by the transport.
      # @raise [SendError]
      def peer_hint!(ctx)
        peer = self.class
        link = ctx.peers.link(peer::PEER)
        unless link
          raise SendError, "#{peer::NAME} isn't paired: pair from #{peer::NAME} (install its skill with " \
                           "#{peer::COMMAND} install-skill, then tell #{peer::NAME} \"pair with chi " \
                           "#{ctx.session_id.to_s[0, 8]}\")"
        end
        address = link.address.to_s.strip
        raise SendError, answers_only_line if address.empty?

        check_hint!(address)
        address
      end

      # peer.quiet_minutes, 0 or more (0: off); a value that isn't an
      # integer is the default.
      def quiet_minutes
        value = Integer(Config.get(QUIET_KEY), exception: false)
        value ? [value, 0].max : QUIET_DEFAULT
      rescue StandardError
        QUIET_DEFAULT
      end

      # How long the pairing has been quiet, in seconds, when that is past
      # peer.quiet_minutes (dormant); nil when it isn't, the setting is 0, or
      # no exchange has a time.
      def dormant_for(ctx)
        quiet = quiet_minutes
        last = last_exchange_at(ctx)
        return nil if quiet.zero? || last.nil?

        idle = @clock.call - last
        idle > quiet * 60 ? idle : nil
      end

      # A model's send to a dormant pairing (#dormant_for): the peer's own
      # session may have gone cold too, so the user decides. In a turn they
      # started from the web or a TUI (ctx.turn_interactive?) it asks, Send
      # or Don't send; in any other turn (a schedule's, a delegate's, a wake
      # turn, chi send's) nobody is there to answer, so it is refused at once.
      # A "Don't send" holds for the rest of the turn. It runs before the
      # transport finds a gone peer (#post), so the words check for one.
      # @raise [SendError]
      def quiet_check!(ctx)
        idle = dormant_for(ctx) or return
        peer = self.class
        quiet = "#{peer::NAME} and chi have exchanged nothing for #{duration(idle)}: its session may be cold"
        still = still_paired(ctx)
        refused = "Don't send to #{peer::NAME} again in this turn: tell your user what you would send, and they " \
                  "send it (#{peer::COMMAND} validate or #{peer::COMMAND} context) if they want to."
        refused = "#{peer::NAME} is #{still}: no need to pair again. #{refused}" if still
        raise SendError, "your user chose not to send to #{peer::NAME} now (#{quiet}). #{refused}" if @lock.synchronize { @declined }
        raise SendError, "#{quiet}, and only your user decides whether to send now (#{QUIET_KEY}). #{refused}" unless ctx.turn_interactive?

        state = [still, "its session may be cold"].compact.join(", but ")
        answer = ctx.ask_user(question: "#{peer::NAME} last heard from chi #{duration(idle)} ago: #{state}. Send?",
                              header: peer::NAME, options: [SEND, DONT_SEND], effects: { SEND => :spend })
        return if answer && (Array(answer[:selected]).first == SEND || Array(answer[:selected_indices]).first&.zero?)

        @lock.synchronize { @declined = true }
        raise SendError, "your user chose not to send to #{peer::NAME} now (#{quiet}). #{refused}"
      end

      # STILL_PAIRED, or nil when the peer is known to be gone (#link_gone?):
      # that one does need a new pairing.
      def still_paired(ctx)
        link = ctx.peers.link(self.class::PEER)
        STILL_PAIRED if link && !link_gone?(link)
      end

      # The newest time chi and the peer exchanged anything: the pairing,
      # chi's sends to it (PeerExchanges, last-send.json) and its messages,
      # in this session and the one it continues (a continue copies the
      # pairing with its paired_at, and the new link's logs start empty).
      # @return [Time, nil]
      def last_exchange_at(ctx)
        name = self.class::PEER
        stamps = [ctx.peers.link(name)&.paired_at, last_send(ctx)&.dig("at")]
        [ctx.session_id, ctx.continues].compact.each do |id|
          stamps.concat(PeerExchanges.read(id, state_dir: ctx.session_state_dir)
                                     .filter_map { |entry| entry["at"] if entry["t"] == "sent" && entry["peer"].to_s == name })
          stamps << newest_message(id, name, ctx.session_state_dir)&.at
        end
        stamps.filter_map { |stamp| time_of(stamp) }.max
      end

      def newest_message(id, name, state_dir)
        PeerMailbox.serials(id, name, state_dir: state_dir).reverse_each do |serial|
          found = PeerMailbox.message(id, name, serial, state_dir: state_dir)
          return found if found
        end
        nil
      rescue PeerMailbox::Invalid, SessionPaths::InvalidId
        nil
      end

      def time_of(stamp)
        stamp.is_a?(String) ? Time.iso8601(stamp) : nil
      rescue ArgumentError
        nil
      end

      # +seconds+ in a few words: "45 min", "2 h", "3 d".
      def duration(seconds)
        minutes = (seconds / 60).floor
        if minutes < 60 then "#{minutes} min"
        elsif minutes < 1440 then "#{minutes / 60} h"
        else "#{minutes / 1440} d"
        end
      end

      # A pairing with no address: the peer can answer, chi can't send.
      def answers_only_line
        peer = self.class
        "#{peer::NAME} paired for answers only (it runs where chi can't reach it): chi can't send to it; pair " \
          "again from #{peer::NAME} with an address chi can reach"
      end

      # The status card; nil, so the command adds no text. Unpaired, a
      # bundle whose peer lists itself shows the sessions here, that none
      # is, or the wait (PeerPairing#unpaired_card).
      def status(ctx)
        peer = self.class
        id = ctx.session_id
        link = id && ctx.peers.link(peer::PEER)
        return nil if id && !link && !paired_the_old_way?(ctx) && unpaired_card(ctx)

        address = link&.address.to_s.strip
        lines = if link && !address.empty?
                  paired_lines(address)
                elsif link
                  ["**paired** for answers only: #{peer::NAME} can answer here, chi can't send to it (it paired " \
                   "with no address chi can reach)"]
                elsif id && paired_the_old_way?(ctx)
                  ["**paired the old way: pair again** (install the skill first: Install skill below, then tell " \
                   "#{peer::NAME} \"pair with chi #{id[0, 8]}\")."]
                else
                  id_words = id ? "; #{peer::NAME} needs the id, #{id[0, 8]}, only when several chi sessions run in its project" : ""
                  setup = skill_installed?(ctx) ? "" : "install the chi-peer skill (Install skill below), then "
                  ["**not paired.** In #{peer::APP}, #{setup}tell " \
                   "#{peer::NAME} \"pair with chi\" (#{peer::COMMAND} pair waits for it#{id_words})."]
                end
        paired = !link.nil?
        rows, row_actions = started_rows(ctx, link) if link
        lines << "last send: #{last_send_line(ctx)}" if id && last_send(ctx)
        if link && !address.empty? && (idle = dormant_for(ctx))
          quiet = ["quiet #{duration(idle)}", still_paired(ctx)].compact.join(", ")
          lines << "#{quiet}: a send from the model asks first"
        end
        if link
          last = ctx.peers.last_message(peer::PEER)
          lines << "last message from #{peer::NAME} (its text in the conversation): #{message_line(last)}"
        end
        lines << "skill: **differs from this bundle's**: #{peer::COMMAND} install-skill (Replace), then pair again" if skill_differs?(ctx)
        lines << hook_note if hook_note
        lines.concat(status_extra_lines(ctx))
        lines << transport_line
        actions = Array(row_actions) + [{ label: "Refresh", command: peer::COMMAND }]
        actions << start_action if !link && id && start_prompt
        actions << { label: "Install skill", command: "#{peer::COMMAND} install-skill" } unless skill_installed?(ctx)
        state = if link && link_gone?(link) then "ended"
                elsif paired then "paired"
                else "not paired"
                end
        ctx.card(id: peer::STATUS_CARD, title: "#{peer::BUNDLE}: #{state}",
                 body: lines.join("\n\n"), actions: actions, rows: rows)
        nil
      end

      def last_send(ctx)
        path = File.join(ctx.session_dir(create: false), LAST_SEND)
        File.file?(path) ? JSON.parse(File.read(path)) : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end

      def last_send_line(ctx)
        sent = last_send(ctx)
        "#{ago(sent["at"])} · #{sent["kind"]} · #{sent["title"]}#{last_send_detail(sent)}"
      end

      def last_send_detail(sent)
        where = sent["payload"] ? "in `#{sent["payload"]}`" : "inline"
        " (#{sent["chars"]} chars, #{where})"
      end

      def message_line(message)
        return "none yet" unless message

        ["##{message.serial}", message.summary, ago(message.at)].compact.join(" · ")
      end

      def ago(stamp)
        seconds = (Time.now - Time.iso8601(stamp.to_s)).to_i
        if seconds < 60 then "just now"
        elsif seconds < 3600 then "#{seconds / 60} min ago"
        elsif seconds < 86_400 then "#{seconds / 3600} h ago"
        else Time.iso8601(stamp).localtime.strftime("%Y-%m-%d %H:%M")
        end
      rescue ArgumentError
        stamp.to_s
      end

      # /<peer> install-skill [--yes]
      def install_skill(ctx, yes:)
        peer = self.class
        target, text = skill_target_and_text(ctx)
        return "#{peer::COMMAND} install-skill: this bundle has no scripts/#{SKILL_FILE}; reinstall it (chi bundle install #{peer::BUNDLE} --force)" unless text

        yes ? write_skill(ctx, target, text) : skill_card(ctx, target, text)
      end

      # Where install-skill writes the peer's skill and what it writes:
      # [target, text]; the text nil when the bundle has no skill file.
      def skill_target_and_text(ctx)
        target = File.join(peer_dir, "skills", "chi-peer", "SKILL.md")
        source = self.class::SCRIPTS_DIRS.map { |dir| File.join(dir, SKILL_FILE) }.find { |path| File.file?(path) }
        return [target, nil] unless source

        substitutions = { PAIR_PLACEHOLDER => File.join(File.dirname(source), "pair"),
                          PAIR_REMOTE_PLACEHOLDER => File.join(File.dirname(source), "pair-remote"),
                          PAYLOADS_PLACEHOLDER => tilde(ctx.data_dir) }.merge(skill_substitutions(ctx))
        [target, substitutions.reduce(File.read(source)) { |skill, (placeholder, value)| skill.gsub(placeholder, value) }]
      end

      # Whether the peer's installed skill isn't what install-skill would
      # write (an older bundle's, or the user's edit): the status card says
      # so. Not installed, or unreadable: no.
      def skill_differs?(ctx)
        target, text = skill_target_and_text(ctx)
        text && File.file?(target) && File.read(target) != text
      rescue SystemCallError
        false
      end

      def skill_installed?(ctx)
        target, text = skill_target_and_text(ctx)
        text && File.file?(target) && File.read(target) == text
      rescue SystemCallError
        false
      end

      def skill_card(ctx, target, text)
        peer = self.class
        current = File.file?(target) ? File.read(target) : nil
        state = if current.nil? then "Not installed yet."
                elsif current == text then "Installed and up to date."
                else "Installed, and different from this bundle's (Replace overwrites it):\n\n```diff\n#{diff(target, text)}\n```"
                end
        body = ["#{peer::APP}'s side: it pairs (`pair with chi`), answers validates and replies into chi.",
                "target: `#{target}`", state, setup_paragraph(ctx)]
        actions = if current == text
                    []
                  else
                    [{ label: current ? "Replace" : "Install", command: "#{peer::COMMAND} install-skill --yes" }]
                  end
        if start_hook?
          hooked = hook_state == :current
          body << (hooked ? "start hook: added (`#{hook_file}`)" : hook_paragraph)
          # Its button opens the hook's card, the merged file as a diff, whose
          # own Add writes it (the plan: the diff before the write).
          body << "Add the start hook shows the merged file first; its card's Add writes it." unless hooked
          actions << { label: "Add the start hook…", command: "#{peer::COMMAND} install-hook" } unless hooked
        end
        ctx.card(id: peer::SKILL_CARD, title: "#{peer::NAME}'s chi-peer skill", body: body.join("\n\n"), actions: actions)
        nil
      end

      def write_skill(ctx, target, text)
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, text)
        skill_installed(ctx)
        ctx.card(id: self.class::SKILL_CARD, title: "#{self.class::NAME}'s chi-peer skill",
                 body: "Installed `#{target}`. #{installed_line(ctx.session_id.to_s[0, 8])}")
        nil
      rescue SystemCallError => e
        "#{self.class::COMMAND} install-skill: couldn't write #{target}: #{e.message}"
      end

      # The first lines of `diff -u installed new`.
      def diff(target, text)
        Tempfile.create(["chi-peer", ".md"]) do |file|
          file.write(text)
          file.flush
          out, = Open3.capture2("diff", "-u", "--label", "installed", "--label", "this bundle's", target, file.path)
          lines = out.lines
          lines = lines.first(DIFF_LINES) + ["… #{lines.size - DIFF_LINES} more lines\n"] if lines.size > DIFF_LINES
          lines.join.chomp
        end
      rescue SystemCallError
        "(diff isn't there to show how)"
      end

      def tilde(path) = Paths.tilde(path)

      def follow_up(kind)
        case kind
        when "context" then "#{self.class::NAME} takes it in; it answers only if something in it is wrong."
        else "#{self.class::NAME}'s answer comes as a message with its text; don't wait or poll."
        end
      end

      # <HHMMSS>-<slug>.md in ctx.session_dir, readable by its owner only.
      def write_payload(ctx, title, text)
        dir = ctx.session_dir
        base = "#{Time.now.strftime("%H%M%S")}-#{slug(title)}"
        path = File.join(dir, "#{base}.md")
        n = 1
        path = File.join(dir, "#{base}-#{n += 1}.md") while File.exist?(path)
        File.open(path, "w", 0o600) { |file| file.write(text) }
        path
      rescue SystemCallError => e
        raise SendError, "couldn't write the payload file: #{e.message}"
      end

      def record(ctx, **send)
        entry = { at: Time.now.utc.iso8601, **send }
        @lock.synchronize { File.write(File.join(ctx.session_dir, LAST_SEND), JSON.generate(entry)) }
      rescue SystemCallError => e
        ctx.log.info(:last_send_not_saved, error: e.message)
      end

      def exchange(ctx, **entry)
        PeerExchanges.append(ctx.session_id, { peer: self.class::PEER, **entry }, state_dir: ctx.session_state_dir)
      rescue SystemCallError, IOError, JSON::GeneratorError => e
        ctx.log.warn("peer_exchange_not_saved", error: e.message)
      end

      def slug(title)
        slug = title.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")[0, SLUG_CHARS].delete_suffix("-")
        slug.empty? ? "part" : slug
      end

      def one_line(text)
        line = text.to_s.gsub(/\s+/, " ").strip
        line.length > TITLE_CHARS ? "#{line[0, TITLE_CHARS - 1]}…" : line
      end
    end
  end
end
