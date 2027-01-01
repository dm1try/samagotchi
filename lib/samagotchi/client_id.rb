# frozen_string_literal: true

module Samagotchi
  # Who sent a turn, a line or an answer: its client_id, as a turn's origin,
  # an input file and the events carry it. The one table of the ids chi
  # makes (ROWS: one Sender row each), and what each may do. No requires,
  # so any file can use it.
  module ClientId
    # A web tab (web:<random>, per tab); web:restart, the page's Restart.
    WEB_PREFIX = "web:"
    WEB_RESTART = "web:restart"
    # A web page's first prompt when creating a session.
    WEB_CREATE = "web:create"
    # The owner's turn or command route (POST /api/sessions/:id/turn,
    # /command) given no client_id (a script, curl with the owner's token):
    # named at that seam, a web tab's rights, never a silent nil.
    WEB_UNNAMED = "web:unnamed"
    # An attached chi TUI: tui:<pid>.
    TUI_PREFIX = "tui:"
    # chi send's turns and commands.
    CLI_SEND = "cli:send"
    # chi answer's answers (a parent agent's, Guardrails::ParentPolicy).
    CLI_ANSWER = "cli:answer"
    # An agent's chi send (Claude Code, Codex, an MCP host, another chi
    # session's shell; AgentCaller names it): agent:<name>. Not the owner:
    # it restarts no stopped session, brings back no archived one, runs no
    # ! line.
    AGENT_PREFIX = "agent:"
    # The longest name an agent's id carries (AgentCaller.clean).
    AGENT_NAME_MAX = 32
    # Another chi session's question (its model's ask_session tool):
    # session:<id8>. As an agent's, and always a visitor (Visitor); no
    # session command, never merged into a running turn.
    SESSION_PREFIX = "session:"
    # The owner's own words another chi session's model passed on (its
    # forward tool): forward:<id8> of that session. Delivered as an agent's
    # (a model chose where they go), a visitor for its header; but the owner
    # wrote them: never counted toward session.max_wakes, drawn open, and the
    # owner is there for the turn (UnansweredLimit).
    FORWARD_PREFIX = "forward:"
    # chi restart.
    CLI_RESTART = "cli:restart"
    # A delegating parent's task or follow-up: delegate:<parent8>, with
    # DELEGATE_UNATTENDED after it when nobody is there for the parent's turn
    # (.unattended_delegate?); an older chi reads both alike.
    DELEGATE_PREFIX = "delegate:"
    DELEGATE_UNATTENDED = ":unattended"
    private_constant :DELEGATE_UNATTENDED
    # A delegate child's report (ChildReports): child:<child8>.
    CHILD_PREFIX = "child:"
    # A turn chi ran because an attached context source changed:
    # context:<name> (Worker's context wake).
    CONTEXT_PREFIX = "context:"
    # A turn chi ran because a peer agent's message asked: peer:<name>
    # (Worker's mail wake, WorkerInbound::MailWake).
    PEER_PREFIX = "peer:"
    # A turn chi ran because a background task this session started
    # finished unseen: task:<task id> (Worker's task finish wake).
    TASK_PREFIX = "task:"
    # The line a worker runs at a turn's end for the agent's approved plugin
    # switch (plan D: /reload NAME --to HASH --yes), and the wake turn its
    # result starts: switch:<bundle>. Never interactive nor the owner's: a
    # sender naming itself so at a Bridge's /command is refused, as any
    # unknown id is; only the worker passes the line's two flags itself.
    SWITCH_PREFIX = "switch:"
    # chi's own turns; system:reminder, the turn queued when reminders are due.
    SYSTEM_PREFIX = "system:"
    REMINDER = "system:reminder"
    # A durable schedule's turn (chi schedule, the schedule tools):
    # system:schedule:<schedule id>.
    SCHEDULE_PREFIX = "system:schedule:"
    # A plugin's message (Plugin::Sessions#send).
    PLUGIN = "plugin"
    # A relayed answer (RelayVerifier): relay:<parent8>.
    RELAY_PREFIX = "relay:"
    # A participant's turn: participant:<participant id> (chi web stamps it
    # from the participant's token, never from the request's body). Not
    # their author (Speaker::PARTICIPANT_PREFIX, "p:<id>"), which says who
    # wrote a turn: this says which sender delivered it.
    PARTICIPANT_PREFIX = "participant:"
    # A worker's own first prompt (spawn_session's) when no sender was
    # saved for it (WorkerInbound#initial_origin: a person's session saves
    # no first_turn_client_id, nor did an older chi): the owner's, as chi
    # send's. Seen in turn_drawings.jsonl and a turn's SSE origin, labelled
    # as no sender is (the TUI's "user", the web's none).
    FIRST_PROMPT = "spawn:first"
    # A person's answer to a card that queues a command (ContinueOffer's
    # Continue / Stop: a TUI's or the web's answer names no sender, only
    # chi answer's does): the owner's, labelled as no sender is.
    CARD_ANSWER = "card:answer"

    # One sender: its id (+match+: the whole id, or a prefix ending in ":"
    # for the ids that carry a suffix) and what it may do:
    #   human       — a human's input (a web tab, a chi TUI, chi send, a
    #                 participant: never automatic input);
    #   owner       — the owner's input: session commands (CommandIntake),
    #                 un-archive and wake resets (Worker#user_input);
    #   interactive — a screen that shows a command's reply and can answer
    #                 it (CacheConfirm, /parent-answers);
    #   wake        — the InboxDelivery::WakePolicy row a delivery reads
    #                 (only :send un-stops and un-archives);
    #   origin      — LastTurn#origin / TurnOrigin#source;
    #   source      — a merged line's Steer source: a String, nil (the
    #                 user's own), :automatic ("automatic:<id>") or :named
    #                 (the client id itself: an agent's "agent:<name>");
    #   label       — the TUI's and the web's word for it (turn_events.js
    #                 CLIENT_LABELS keeps the same; nil: as no sender, the
    #                 TUI's "user", the web's none);
    #   closed      — chi web draws its turn's opening closed, one row
    #                 (ClientId.closed?, docs/internals/web-frontend.md, How
    #                 each kind starts): by default what no human typed in a
    #                 chi screen (!human); chi send's too (the desktop helper
    #                 and scripts send as it), and a forward's isn't (its
    #                 words are the owner's).
    Sender = Data.define(:match, :human, :owner, :interactive, :wake, :origin, :source, :label, :closed) do
      def initialize(closed: nil, **fields) = super(closed: closed.nil? ? !fields[:human] : closed, **fields)

      def prefix? = match.to_s.end_with?(":")
    end

    person = { human: true, owner: true, interactive: true, wake: :send, origin: "client", source: nil }
    unattended = { human: false, owner: false, interactive: false, wake: :automatic, origin: "client", source: :automatic,
                   label: "automatic" }

    # An agent's message: no human's, never the owner's; its source and
    # label carry its name (Steer.source_for_client, #label_for).
    agent = Sender.new(match: AGENT_PREFIX, human: false, owner: false, interactive: false, wake: :agent, origin: "agent",
                       source: :named, label: "agent")
    # Another chi session's question: delivered as an agent's is.
    session_question = agent.with(match: SESSION_PREFIX, origin: "session", label: "session")
    # The owner's words another session's model passed on.
    forwarded = agent.with(match: FORWARD_PREFIX, origin: "forward", label: "forwarded", closed: false)

    # A participant: a human's input, never the owner's.
    participant = Sender.new(match: PARTICIPANT_PREFIX, human: true, owner: false, interactive: false, wake: :participant,
                             origin: "participant", source: "participant", label: "invited")

    # Every id chi makes: an allowlist. Delegates, plugins, reminders,
    # context changes and any id chi doesn't know (UNKNOWN) are no human's.
    # Whether chi web draws a sender's opening closed: its row's closed
    # (ClientId.closed?, which Speaker.closed_sender? reads).
    # Worker::CommandQueue uses distinct sender rules for session commands:
    #   rule       road                            why
    #   confirm?   /thinking, /reasoning-history   only an interactive screen can answer; cards cannot
    #   user_ui?   /reload                         only an interactive screen can answer
    #   yours?     /edits                          owner only; chi send is an owner road
    ROWS = [
      Sender.new(match: WEB_PREFIX, **person, label: "web"),
      Sender.new(match: WEB_RESTART, **person, label: "web"),
      Sender.new(match: WEB_CREATE, **person, label: "web"),
      Sender.new(match: WEB_UNNAMED, **person, label: "web"),
      Sender.new(match: TUI_PREFIX, **person, label: "tui"),
      Sender.new(match: CLI_SEND, **person, interactive: false, source: "chi_send", label: "chi send", closed: true),
      Sender.new(match: FIRST_PROMPT, **person, interactive: false, label: nil),
      Sender.new(match: CARD_ANSWER, **person, interactive: false, wake: :automatic, label: nil),
      # chi answer's: no human's input (a parent agent's), but CommandIntake
      # lets its commands run (CommandIntake::ALLOWED_IDS).
      Sender.new(match: CLI_ANSWER, **unattended, label: "chi answer"),
      Sender.new(match: CLI_RESTART, **unattended),
      Sender.new(match: DELEGATE_PREFIX, **unattended, wake: :delegate, origin: "delegate", source: "parent_agent",
                 label: "delegate"),
      Sender.new(match: CHILD_PREFIX, **unattended, origin: "delegate_report", source: "delegate_report",
                 label: "delegate report"),
      Sender.new(match: CONTEXT_PREFIX, **unattended, origin: "context"),
      Sender.new(match: PEER_PREFIX, **unattended, origin: "peer", label: "peer"),
      Sender.new(match: TASK_PREFIX, **unattended, origin: "task"),
      Sender.new(match: SWITCH_PREFIX, **unattended, origin: "switch", label: "plugin switch"),
      Sender.new(match: SYSTEM_PREFIX, **unattended, label: "reminder"),
      Sender.new(match: REMINDER, **unattended, origin: "reminder", label: "reminder"),
      Sender.new(match: SCHEDULE_PREFIX, **unattended, wake: :schedule, origin: "schedule", label: "schedule"),
      Sender.new(match: PLUGIN, **unattended, wake: :plugin, source: "plugin_send", label: "plugin"),
      Sender.new(match: RELAY_PREFIX, **unattended),
      agent,
      session_question,
      forwarded,
      participant
    ].freeze

    # No client id: reaches only a worker's own seams (an input file from
    # an older chi, a Bridge POST /turn naming none). A human's (it counts
    # for a delegate child's report and the session's metrics) but never
    # the owner's: every sender names itself (POST /command refuses none;
    # a POST /turn's /word line from none is prose).
    NONE = Sender.new(match: nil, human: true, owner: false, interactive: false, wake: :automatic, origin: "client",
                      source: nil, label: nil)
    # An id chi doesn't know: automatic input, never a human's.
    UNKNOWN = Sender.new(match: nil, **unattended)

    EXACT_ROWS = ROWS.reject(&:prefix?).to_h { |row| [row.match, row] }.freeze
    # Longest first: system:schedule: before system:.
    PREFIX_ROWS = ROWS.select(&:prefix?).sort_by { |row| -row.match.length }.freeze

    module_function

    # The row for +client_id+: the whole id first, then its longest prefix;
    # NONE for nil, UNKNOWN for an id chi doesn't know ("" too).
    # @return [Sender]
    def sender(client_id)
      return NONE if client_id.nil?

      id = client_id.to_s
      EXACT_ROWS[id] || PREFIX_ROWS.find { |row| id.start_with?(row.match) } || UNKNOWN
    end

    # What sent a turn: "delegate" (a delegating parent), "delegate_report"
    # (a child's report), "context" (a context wake), "peer" (a peer's
    # message, a mail wake), "task" (a task finish
    # wake), "switch" (a plugin switch's wake), "forward" (the owner's words
    # from another session), "participant", "reminder", "schedule" (a durable
    # schedule's firing), else "client" (the owner, chi send, a plugin, nil).
    # @return [String]
    def origin(client_id) = sender(client_id).origin

    # Whether +client_id+ is a web tab or a chi TUI, which see a command's
    # reply and can send the line it asks for (CacheConfirm); chi send, a
    # delegate, a plugin, chi itself and nil are not.
    def interactive?(client_id) = sender(client_id).interactive

    # The ids of a screen whose input box sent the line, whole: a web tab's
    # own (turn_events.js newClientId), the start page's, a terminal's (with
    # its host from another machine, RemoteConnector.client_id).
    TYPED_FORMS = [/\Aweb:[a-z0-9]{8}\z/, /\A#{WEB_CREATE}\z/, /\Atui:\d+(@[^:\s]*)?\z/].freeze

    # Whether +client_id+ says the line was typed in a tab or a terminal: one
    # of TYPED_FORMS and nothing else. A button's line adds a suffix to its
    # tab's id (web:<tab>:objectives), so it is not, and no form to come is.
    def typed?(client_id) = TYPED_FORMS.any? { |form| form.match?(client_id.to_s) }

    # Whether a page's button wrote the line: the page's Restart, or a
    # button's suffix on its tab's id (web:<tab>:objectives). The owner
    # pressed it, but the words are the page's.
    def button?(client_id) = client_id == WEB_RESTART || client_id.to_s.match?(/\Aweb:[^:]+:/)

    # Whether +client_id+ (a turn's or a line's origin) is a human's input.
    def human?(client_id) = sender(client_id).human

    # Whether +client_id+ is the owner's input: not a participant's, not
    # automatic, never nil.
    def owner?(client_id) = sender(client_id).owner

    # The WakePolicy row a turn delivery from +client_id+ reads (deliver_turn's
    # two liveness checks): :send for a person (a web tab, a chi TUI, chi
    # send), :schedule, :plugin, :delegate or :participant for those
    # senders, :automatic for anything else (nil too: deliver_turn refuses it
    # first). Only :send un-stops a stopped session or starts an archived one.
    # @return [Symbol]
    def wake_kind(client_id) = sender(client_id).wake

    # Whether +client_id+ is a parent agent's line (chi send's, chi answer's,
    # an agent's): the ids chi web's parent gates hold to
    # guardrails.parent_answers (Web::SessionCreate#parent_gate and its
    # callers).
    def parent_line?(client_id) = [CLI_SEND, CLI_ANSWER].include?(client_id.to_s) || agent?(client_id)

    # The name in a mail wake's id (peer:<name>), cleaned as a label reads
    # it ("?" when nothing is left); nil for another id.
    def peer_name(client_id)
      return nil unless sender(client_id).match == PEER_PREFIX

      name = client_id.to_s.delete_prefix(PEER_PREFIX).downcase.gsub(/[^a-z0-9]/, "")[0, 24]
      name.empty? ? "?" : name
    end

    # The client id an agent's message carries: agent:<name> (a name
    # AgentCaller.clean gave).
    def agent(name) = "#{AGENT_PREFIX}#{name}"

    # Whether +client_id+ is an agent's (agent:<name>); another session's
    # question (session:) is not one.
    def agent?(client_id) = sender(client_id).match == AGENT_PREFIX

    # Whether chi web draws an opening from +client_id+ closed (one row, as
    # a delegate report's): any sender but the owner typing in a chi screen
    # (a web tab, a chi TUI, a participant), their words another session
    # passed on (forward:), a worker's own first prompt and none (an older
    # chi's, a one-shot's). An id chi doesn't know is closed.
    def closed?(client_id) = sender(client_id).closed

    # The client id another session's question carries: session:<id8>.
    def session(session_id) = "#{SESSION_PREFIX}#{session_id.to_s[0, 8]}"

    # Whether +client_id+ is another session's question (session:<id8>).
    def session?(client_id) = sender(client_id).match == SESSION_PREFIX

    # The id8 in a session question's id, cleaned again as a header or a
    # label reads it ("?" when nothing is left); nil for another id.
    def session_name(client_id)
      session?(client_id) ? id8_of(client_id, SESSION_PREFIX) : nil
    end

    # The client id the owner's words carry into another session:
    # forward:<id8> of the session whose model passed them on.
    def forward(session_id) = "#{FORWARD_PREFIX}#{session_id.to_s[0, 8]}"

    # Whether +client_id+ is the owner's words another session passed on.
    def forward?(client_id) = sender(client_id).match == FORWARD_PREFIX

    # The id8 in a forward's id, cleaned as #session_name's; nil for another id.
    def forward_name(client_id) = forward?(client_id) ? id8_of(client_id, FORWARD_PREFIX) : nil

    def id8_of(client_id, prefix)
      name = client_id.to_s.delete_prefix(prefix).gsub(/[^A-Za-z0-9_-]/, "")[0, 8]
      name.empty? ? "?" : name
    end
    private_class_method :id8_of

    # The name in an agent's id, cleaned again as a header or a label
    # reads it (a thin client's id comes as it typed it): "agent" when
    # nothing is left; nil for an id that isn't an agent's.
    def agent_name(client_id)
      return nil unless agent?(client_id)

      name = client_id.to_s.delete_prefix(AGENT_PREFIX).downcase.gsub(/[^a-z0-9_-]/, "")[0, AGENT_NAME_MAX]
      name.empty? ? "agent" : name
    end

    # The client id a participant's turn carries (chi web's, from their
    # grant): participant:<participant id>.
    def participant(participant_id) = "#{PARTICIPANT_PREFIX}#{participant_id}"

    # Whether +client_id+ is a participant's.
    def participant?(client_id) = sender(client_id).wake == :participant

    # The client id a delegating parent's task and follow-ups carry:
    # delegate:<parent8>, or delegate:<parent8>:unattended.
    # @param unattended [Boolean] nobody is there for the parent's turn (TurnContext#unattended)
    def delegate(parent_id, unattended: false)
      "#{DELEGATE_PREFIX}#{parent_id.to_s[0, 8]}#{DELEGATE_UNATTENDED if unattended}"
    end

    # Whether +client_id+ is a delegating parent's.
    def delegate?(client_id) = sender(client_id).match == DELEGATE_PREFIX

    # Whether +client_id+ is a parent's whose turn nobody was there for.
    def unattended_delegate?(client_id) = delegate?(client_id) && client_id.to_s.end_with?(DELEGATE_UNATTENDED)

    # The client id of a worker's line and wake turn for the agent's plugin
    # switch: switch:<bundle>.
    def switch(bundle) = "#{SWITCH_PREFIX}#{bundle}"

    # The client id a durable schedule's turn carries: system:schedule:<id>.
    def schedule(schedule_id) = "#{SCHEDULE_PREFIX}#{schedule_id}"

    # Whether +client_id+ is a schedule's firing.
    def schedule?(client_id) = client_id.to_s.start_with?(SCHEDULE_PREFIX)
  end
end
