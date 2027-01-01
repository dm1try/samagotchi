# frozen_string_literal: true

require "fileutils"
require_relative "../log"
require_relative "../paths"
require_relative "../session_metrics/cost"
require_relative "../session_metrics/usage"
require_relative "../guardrails/context"
require_relative "../hook_question"
require_relative "../idle_client"
require_relative "../tool_ids"
require_relative "../tool_found"
require_relative "../cache_confirm"
require_relative "../user_typed"
require_relative "../speaker"
require_relative "service"
require_relative "side_question"

module Samagotchi
  # Context#saved_session reads it; Sessions and AttachedContext load it too.
  autoload :Session, File.expand_path("../session", __dir__)
  autoload :PluginSessionState, File.expand_path("../plugin_session_state", __dir__)
  # Context#objectives reads it; the kit shouldn't carry its files.
  autoload :Objectives, File.expand_path("../objectives", __dir__)
  # Context#last_answer reads them.
  autoload :AnswerTail, File.expand_path("../answer_tail", __dir__)
  autoload :AnswerText, File.expand_path("../answer_text", __dir__)
  # Context#redact reads it.
  autoload :Redact, File.expand_path("../redact", __dir__)

  module Plugin
    # Loaded on first ctx.sessions / ctx.context (or a bundle naming
    # Sessions::Error): they pull in the session, delivery and bridge
    # client files (~150), which a plugin that never calls them, and the
    # bundle test kit, don't need.
    autoload :Sessions, File.expand_path("sessions", __dir__)
    autoload :AttachedContext, File.expand_path("attached_context", __dir__)
    autoload :Peers, File.expand_path("peers", __dir__)
    autoload :Panes, File.expand_path("panes", __dir__)
    # ctx.http's file needs only json and uri (net/http loads with the first
    # real request); autoloaded so a bundle can name HttpError at load time.
    autoload :Http, File.expand_path("http", __dir__)
    autoload :HttpError, File.expand_path("http_errors", __dir__)
    autoload :HttpCancelled, File.expand_path("http_errors", __dir__)
    autoload :Judgments, File.expand_path("judgments", __dir__)
    autoload :Secrets, File.expand_path("secrets", __dir__)
    autoload :Chips, File.expand_path("chips", __dir__)
    autoload :PanelWords, File.expand_path("panel_words", __dir__)
    # ctx.grants' front: loaded with a bundle's first call (it loads Grants).
    autoload :SessionGrants, File.expand_path("session_grants", __dir__)
    # ctx.reply's value: loaded with the first reply a bundle builds.
    autoload :Reply, File.expand_path("reply", __dir__)
    autoload :SignIn, File.expand_path("sign_in", __dir__)
    # ctx.project's value: it reads the guardrails' denylist, which a
    # plugin that never asks (and the bundle test kit) doesn't load.
    autoload :Project, File.expand_path("project", __dir__)
    # ctx.conversation's value: loaded with a bundle's first call (it loads
    # the edits' core, LLMContextPlugin).
    autoload :Conversation, File.expand_path("conversation", __dir__)
    autoload :ConversationError, File.expand_path("conversation", __dir__)

    # The Engine's side of a Context: callables, so the Engine itself is
    # never handed out. +messages+ returns the conversation, +notify+ takes
    # (text, level, label, fallback_for:), +ask_user+ takes a HookQuestion
    # (the plugin's label in it) like the hook runtime's, +card+ takes
    # Engine#show_card's keywords and returns the id, +ask_model+ takes
    # (chat messages, timeout:, max_tokens:, cancel_controller:, model:: a
    # configured model ref, nil for the session's) and returns the answer
    # text.
    # +messages_partial+ says whether +messages+ leaves out a running turn;
    # +prompt_files+ returns the files whose text the built system prompt
    # holds (SystemPrompt#prompt_files, [] before a build); +model_name+
    # (the session's resolved model ref, live after /model) and
    # +state_dir+ are what ctx.sessions forks with, and +setup+ (the
    # session's own SessionSetup), which a fork copies; +model_key+ is the
    # model's memory overlay key (ctx.model, ctx.model_key).
    # +steer+ takes (text, label), +stop_turn+ and +stop_generation+
    # (reason, label), each true when it acted on a running turn.
    # +frontend+ returns the Engine's interface (:worker or
    # :non_interactive), which ctx.frontend names for plugins.
    # +toolkit+ returns the session's toolkit name, +declared_tools+ the
    # tool names its next turn declares, +use_toolkit+ takes a name and
    # returns whether it staged it (Engine#use_toolkit); +load_tools+ takes
    # (names, bundle) and returns the wire names it staged
    # (Engine#load_tools).
    # +cancel_controller+ takes (handler:) and returns the controller a
    # ctx.http call without cancel: uses, nil for none: an init task's own,
    # else the running turn's for work done for it (the turn's thread, or a
    # plugin handler: +handler+) until the turn has ended. +current_cancel+
    # returns the controller +cancelled+ reads on the calling thread (an init
    # task's own, else the running turn's; nil for none): ctx.cancel_controller.
    # +cost+ returns the session's spend now (SessionMetrics::Cost),
    # +usage+ its work now (SessionMetrics::Usage).
    # +cache_confirm+ takes (line, changed) and returns a
    # CacheConfirm::Confirm when the change must ask first (CacheConfirm.ask
    # with cost :full), else nil. +model_names+ returns the names the
    # session's model is looked up under (EffectiveModel#names).
    # +candidate_proposed+ takes (candidate): a late proposal no owner
    # prompt mentions, for the candidate judge (Engine#judge_late_candidates).
    # +judgments+ returns the SystemOne::Judgments ctx.judge, ctx.judge_later
    # and ctx.judgments ask and label through.
    # +secrets_store+ takes (bundle) and returns the store ctx.secrets keeps
    # that bundle's secrets in (Secrets::FileStore; the test kit's in memory).
    # +sign_in+ takes (bundle, title:, button:, timeout:, port:, path:, cancel:) and
    # the block that builds the address, and returns the SignIn flow
    # (Engine#start_sign_in; the test kit's opens no port).
    # +turn_interactive+ returns whether the running turn came from a screen
    # that can answer a question (ClientId.interactive?: a web tab, a TUI).
    # +chips+ returns the session's chip store ctx.chips writes through
    # (SessionChips, announcing :chips_updated; the test kit's in memory),
    # nil with no session yet.
    # +commands+ returns the session's Commands::Registry, which ctx.reply
    # resolves an action's ask: against (nil: none).
    # +grants+ returns the session's grants ctx.grants works on
    # (SessionGrants::Store; the test kit's double), nil with no session.
    # +panels+ returns the session's store of panel words ctx.panels writes
    # through (SessionChips with PanelWords::FILE, announcing :chips_updated;
    # the test kit's in memory), nil with no session yet. +panel_names+
    # (bundle) returns that bundle's session_bar panels' names from its
    # manifest, nil when it isn't at hand (ctx.panels then checks a name's
    # shape only). +conversation+ takes (handler: true when a hook of
    # the plugin runs on this thread) and returns where ctx.conversation's call
    # lands (LLMContextPlugin::Place), or a key of Conversation::WORDS for a
    # place it can't (Engine#plugin_conversation_place; the test kit's in memory).
    Host = Struct.new(:session_id, :cwd, :messages, :messages_partial, :notify, :ask_user, :cancelled, :card,
                      :ask_model, :model_name, :model_key, :state_dir, :scratch, :setup, :prompt_files,
                      :steer, :stop_turn, :stop_generation, :frontend, :toolkit, :declared_tools, :use_toolkit, :load_tools,
                      :cancel_controller, :cost, :usage, :turn_author, :cache_confirm, :model_names,
                      :candidate_proposed, :judgments, :turn_running, :current_cancel, :secrets_store,
                      :sign_in, :turn_interactive, :chips, :commands, :grants, :panels, :panel_names, :conversation,
                      :projects, :fork_model, keyword_init: true)

    # ctx.ask_model failed: the model couldn't be reached, timed out, or
    # sent nothing usable. The message says why, for the user.
    class ModelError < StandardError; end

    # ctx.ask_model was cancelled (its cancel: controller).
    class ModelCancelled < ModelError; end

    # What a plugin's handlers get as +ctx+ (docs/plugins.md): the session
    # they run for, the bundle's settings and storage, a log, and the
    # user-facing helpers hooks have. One per plugin, for the Engine's life:
    # each read is of the session now.
    #
    # The helpers (notify, ask_user, steer, stop_turn, stop_generation)
    # are a plugin's one surface for them. Inside one of the plugin's event
    # handlers (#with_event, on the handler's thread) they are that fire's
    # event[:x]: stop_turn in before_tool_call also denies the pending
    # call, and steer, stop_turn and stop_generation do nothing once the
    # turn is over. Anywhere else (a command, an init task, a thread the
    # handler started) they act on the session now, through the Host.
    class Context
      # Thread.current key: {Context => the event its handler runs for}.
      CURRENT_EVENTS = Service::CURRENT_EVENTS
      # Thread.current key: {Context => true} while one of its commands runs
      # (#as_command).
      CURRENT_COMMANDS = Service::CURRENT_COMMANDS
      # Debug-log records tagged plugins, with bundle=<bundle> (tags are a
      # closed list, LogLine::TAGS).
      class Logger
        def initialize(bundle)
          @bundle = bundle
        end

        %i[debug info warn error].each do |level|
          define_method(level) do |event, **fields|
            Samagotchi::Log.public_send(level, :plugins, event.to_s, bundle: @bundle, **fields)
          end
        end
      end

      # @return [String] the bundle the plugin came with
      attr_reader :bundle

      # config.yml `bundles: <bundle>:` with the session's own values for
      # the bundle laid over it (chi --set BUNDLE.KEY=VALUE, through the
      # Host's setup: SessionSetup#settings's bundles), string keys, frozen.
      # Plugin init and chi.ctx run before the session is bound: with no
      # session id yet it is the config alone, and it is built again once
      # per session id (the session's values never change after it starts).
      # A plugin's initialize(settings) gets the config only: a value a
      # session may set is read here, at call time.
      # @return [Hash]
      def settings
        id = session_id
        cached = @session_settings
        return cached.last if cached && cached.first == id

        values = session_values(id) if id
        merged = id ? overlay(@settings, values || {}) : @settings
        @session_settings = [id, merged].freeze unless id && values.nil?
        merged
      end

      # @return [Logger]
      attr_reader :log

      # @param label [String] "<file> (bundle <name>)", what notices and
      #   questions are labelled by
      # @param host [Host]
      # @param sessions [Object, nil] what #sessions returns instead of a
      #   Sessions over +host+ (the test kit's recording one)
      # @param http_transport [#call, nil] what #http sends through instead
      #   of the network (the test kit's FakeHttp#wire); the default cancel
      #   lookup stays the Context's own
      attr_reader :reload

      def initialize(bundle:, label:, settings:, host:, env: ENV, sessions: nil, http_transport: nil, reload: nil)
        @bundle = bundle.to_s
        @label = label
        @settings = deep_freeze(settings.is_a?(Hash) ? settings : {})
        @host = host
        @env = env
        @log = Logger.new(@bundle)
        @git = Guardrails::GitInfo.new
        @data_dir = nil
        @sessions = sessions
        @http_transport = http_transport
        @http = nil
        @reload = reload
      end

      # The bundle, never the environment it holds (every API key in it).
      def inspect = "#<#{self.class.name} bundle=#{@bundle}>"

      def pretty_print(printer) = printer.text(inspect)

      # @return [String, nil] the session's id (nil before the first one)
      def session_id = @host.session_id.call

      # The id of the tool run whose handler runs now (chi's ToolIds,
      # "t41"), the one the tool's two-arg refs: lambda got for its row:
      # what ties a row to what the handler did. Only on the handler's own
      # thread while it runs; nil elsewhere (a hook, a command, a thread
      # the handler started) and for a run with no id.
      # @return [String, nil]
      def tool_id = ToolIds.current

      # Tell chi which working-set entries this tool listed. Only calls made
      # on the handler's own thread during the tool run are recorded.
      def found(entries)
        entries = [entries] if entries.is_a?(Hash)
        Array(entries).each { |entry| ToolFound.add(entry) }
        nil
      end

      # The folder chi keeps this session's files in, with every other
      # session's: for a path a bundle hands on (vibe-peer's mail flags),
      # never to write in.
      # @return [String]
      def session_state_dir = @host.state_dir&.call || Session.default_state_dir

      # @return [String, nil] the model the session runs on now: its
      #   resolved ref ("host:id"), right after /model too
      def model = @host.model_name&.call

      # @return [String, nil] the model's memory overlay key
      #   (`<name>.<key>.md`, ModelOverlay.key_for), as memory_write
      #   current_model_only names it
      def model_key = @host.model_key&.call

      # The names the session's model is looked up under now, as chi's own
      # per-model config is (models: maps, ModelSettings.find): as
      # typed (an alias), the alias's target, the resolved ref ("host:id"),
      # without the host, the bare id the host serves; deduped, first the
      # most specific. Compare them downcased, first hit, as chi does.
      # @return [Array<String>] frozen; [] when the model doesn't resolve
      def model_names = Array(@host.model_names&.call).map(&:to_s).freeze

      # @return [SessionMetrics::Cost] the session's spend so far, read now:
      #   #total, #reported, #estimated, #side (Float USD) and #known?
      #   (docs/plugins.md); zero and known with no session
      def cost = @host.cost&.call || SessionMetrics::Cost.zero

      # @return [SessionMetrics::Usage] the session's work so far, read now:
      #   #turns, #tool_calls, #tool_calls_by_tool, #steps, #active_ms
      #   (#active_minutes) and #tool_ms_by_tool (docs/plugins.md); zero
      #   with no session
      def usage = @host.usage&.call || SessionMetrics::Usage.zero

      # @return [String, nil] who wrote the running turn when it isn't the
      #   session's owner: a participant's "p:<id>" (chi share); nil for the
      #   owner's turns and between turns. A handler runs with the owner's
      #   power whatever the author (docs/hooks.md).
      def turn_author = @host.turn_author&.call

      # @return [Boolean] whether the running turn was sent from a screen
      #   that shows a question and can answer it now: the owner's web tab or
      #   TUI (ClientId.interactive?; their first prompt and a Continue tap on
      #   such a turn too), and a thin client's POST …/ask (web:unnamed),
      #   which answers through …/answer. False between turns and for every other
      #   turn: chi send's, a schedule's, a delegate's, a wake turn (a peer's,
      #   a task's, attached context's), a participant's, a one-shot run. A
      #   ctx.ask_user in such a turn would wait with nobody there to answer.
      def turn_interactive? = @host.turn_interactive&.call == true

      # @return [String, nil] the name of the session's toolkit ("full" for
      #   one from before toolkits; nil with no session)
      def toolkit = @host.toolkit&.call

      # @return [Array<String>] the tools the session's next turn declares
      #   (its toolkit resolved: a kit name says less than this)
      def declared_tools = Array(@host.declared_tools&.call)

      # Put the session on toolkit +name+ (a plugin's chi.toolkit, or
      # chi's): only before the session's first model reply and never while
      # a turn runs, since the declared tools start every request; it then
      # applies at the next turn's start, and the user is told. Otherwise
      # nothing changes and the plugin can say to run /toolkit NAME.
      # @return [Boolean] whether it was staged
      # @raise [ArgumentError] a toolkit no one declared
      def use_toolkit(name) = !!@host.use_toolkit&.call(name.to_s)

      # Load tools the session reaches but doesn't declare, so the model
      # calls them by name (docs/plugins.md): built-in names, MCP tools'
      # acts_as (mcp_fs_read) or <group>/<tool>. A hint, not access: the
      # tools stay behind the same guardrails, and only a host that takes
      # tool changes (api: anthropic) gets one; elsewhere nothing is sent.
      # Called from before_turn, they load for that turn; anywhere else,
      # from the next turn's start. Idempotent: a declared tool, one loaded
      # before, a removed or unknown one is skipped.
      # @param names [Array<String>]
      # @return [Array<String>] the names staged (wire names)
      # @raise [ArgumentError] +names+ isn't an Array
      def load_tools(names)
        raise ArgumentError, "load_tools takes an Array of tool names" unless names.is_a?(Array)

        Array(@host.load_tools&.call(names.map(&:to_s), @bundle))
      end

      # Whether a change the plugin's command is about to make (its prompt
      # section's text: chi.prompt_changed!) must ask first. nil: apply it
      # now (nothing changes, no model reply yet, a sender no one answers
      # for: chi send, a delegate, chi -p, the line had --yes, or not
      # inside a command). Else a CacheConfirm::Confirm: change nothing and
      # return [text, confirm] from the command, so the TUI prefills the
      # line and the web shows Apply (it sends +line+ with --yes). The cost
      # is a full re-read (the section is in the system prompt's stable
      # part); the text says how big and, on api: anthropic, that preserved
      # thinking is dropped.
      # @param line [String] the command line that applies it, without --yes
      # @param changed [Boolean] whether the section's text would change
      # @return [CacheConfirm::Confirm, nil]
      def cache_confirm(line, changed:)
        return nil unless CacheConfirm.asking?

        @host.cache_confirm&.call(line.to_s, changed ? true : false)
      end

      # Whether the command running on this thread was typed by a person at
      # a UI (the web, a card's button there, an attached TUI): never chi
      # send (the model's own shell can run it), a tool call, a delegate or
      # a participant. What acts as the user on their screen, or writes
      # another agent's settings, runs only then (UserTyped).
      def user_typed? = UserTyped.typed?

      # Whether the session is a `chi scratch` one (deleted when it ends).
      def scratch? = !!@host.scratch&.call

      # ctx.frontend's values, by the Engine's interface.
      FRONTENDS = { non_interactive: :one_shot, worker: :worker }.freeze

      # What runs the session, read now (the host sets it after the plugins
      # load): :one_shot (-p --non-interactive: one turn, then exit) or
      # :worker (a session worker: the web, an attached TUI). A host without
      # one is :worker.
      # @return [Symbol]
      def frontend = FRONTENDS.fetch(@host.frontend&.call, :worker)

      # Whether the session is a delegate child (Session#delegate?): a task
      # another session handed over, not the user's own.
      def delegate? = !!saved_session&.delegate?

      # The id of the session this one continues (a continue's new link,
      # Session#continues), else nil.
      # @return [String, nil]
      def continues = saved_session&.continues

      # Whether the session is a fork (ctx.sessions.fork: /btw keep, a
      # plugin's): it has a parent and isn't a delegate child, and it
      # started from a conversation, so its first prompt isn't its first
      # user message.
      def fork?
        session = saved_session
        !session.nil? && !session.parent_id.nil? && !session.delegate?
      end

      # @return [String] the session's working directory
      def cwd = @host.cwd.call || Dir.pwd

      # @return [String, nil] the git checkout holding #cwd
      def repo_root = @git.root(cwd)

      # The project #cwd belongs to, as chi's memories find it: its kind,
      # root, memories key and dirs, chi's own dirs and the secret checks a
      # reader of files outside the session's folder needs (Plugin::Project).
      # Looked up on every call: #cwd can change, and `chi project init` can
      # mark the folder while the session runs.
      # @return [Project]
      def project = Project.for(cwd, env: @env)

      # Every project's session and card rows, newest first (docs/plugins.md).
      # The array and rows are frozen; names and cards are other projects' text.
      # It reads every session file, so don't call it per token or in a loop.
      # @return [Array<Hash>]
      def projects
        (@host.projects&.call || []).map { |row| row.transform_keys(&:to_sym).freeze }.freeze
      end

      # $XDG_STATE_HOME/samagotchi/plugins/<bundle>/ (Paths.plugin_data_dir),
      # created on first use.
      # @return [String]
      def data_dir
        @data_dir ||= Paths.plugin_data_dir(@bundle, env: @env).tap { |dir| FileUtils.mkdir_p(dir) }
      end

      # This session's own folder under #data_dir, created on use and read
      # now (a continue moves the id on). chi removes it with the session:
      # the layout is core's (PluginSessionState).
      # @param create [Boolean] false for a read: the path, with no folder made
      # @return [String, nil] nil with no session yet
      def session_dir(create: true)
        id = session_id
        id && PluginSessionState.dir(data_dir, id, create: create)
      end

      # The conversation so far, a frozen copy, without the system prompt.
      # While a turn runs, a session worker's (attached TUI, web) adds the
      # turn so far: its prompt, the model's text and the lines merged into
      # it; a one-shot's is the conversation before that turn
      # (#messages_partial?).
      # @param through [String, nil] a turn's id (a message_actions: button
      #   sends one): the conversation up to the end of that turn, so its
      #   answer is the last one in it. Experimental.
      # @return [Array<Hash>]
      # @raise [CommandError] +through+ names no turn of this conversation
      #   with an answer, or its answer is hidden from the model: never the
      #   newest answer instead, and never nothing (a question about nothing)
      def messages(through: nil)
        all = Array(@host.messages.call)
        all = through_turn(all, through.to_s) unless through.nil?
        all.map { |message| message.dup.freeze }.freeze
      end

      # Who wrote +message+ (an entry of #messages or ctx.sessions.read):
      # :owner, :participant, :chi, :sender, :plugin, :model or :tool; nil
      # for a non-Hash (Speaker.of). The message's keys stay chi's own; a
      # copy a plugin kept as JSON (string keys) reads the same.
      # @return [Symbol, nil]
      def speaker(message)
        # On use: the testing kit has no other need of it (its file budget).
        require_relative "../session_messages"
        Speaker.of(message.is_a?(Hash) ? SessionMessages.symbolize(message) : message)
      end

      # A copy of +text+ with what looks like a secret replaced by
      # "[redacted]" and the home folder by "~", by the rules a participant's
      # page uses (Redact; the session's folder stays as it is). By shape
      # only, so not proof that a text is safe to publish (docs/plugins.md).
      # Bytes that aren't valid in the text's encoding are dropped first. An
      # error is raised, never answered with the text as it was.
      # @param text [String]
      # @return [String] UTF-8
      # @raise [ArgumentError] +text+ isn't a String
      def redact(text)
        raise ArgumentError, "ctx.redact takes a String, not #{text.class}" unless text.is_a?(String)

        # Raw bytes are read as UTF-8; another encoding is converted, since
        # the patterns would miss a key in UTF-16 bytes.
        utf8 = if [Encoding::UTF_8, Encoding::BINARY, Encoding::US_ASCII].include?(text.encoding)
                 text.dup.force_encoding(Encoding::UTF_8).scrub("")
               else
                 text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
               end
        Redact.text(utf8, Redact::Viewer.new(cwd: nil))
      end

      # The newest answer's text as the user saw it (AnswerText.visible): the
      # newest bubble of #messages, its thoughts (a cut-off one too) and call
      # markup out. Mid-turn a worker's can be the running turn's interim text.
      # @return [String, nil] nil when there is none, or it was a thought alone
      def last_answer
        found = AnswerTail.find(messages)
        content = found && found[:content]
        text = content.is_a?(String) ? AnswerText.visible(content) : ""
        text.empty? ? nil : text
      end

      # What the session's conversation sends to the model, to read and
      # change from this plugin's hooks and commands (messages-edit P5,
      # Conversation, docs/plugins.md).
      # @return [Conversation]
      def conversation
        @conversation ||= Conversation.new(bundle: @bundle, seat: @host.conversation, handler: -> { in_handler? },
                                           command: -> { in_command? })
      end

      # Run +block+ as one of this plugin's commands (Api's command
      # handlers): until it returns, ctx.conversation knows the call is the
      # command's. Nests; threads the block starts don't inherit it.
      def as_command
        commands = (Thread.current[CURRENT_COMMANDS] ||= {}.compare_by_identity)
        had = commands.key?(self)
        commands[self] = true
        yield
      ensure
        commands&.delete(self) unless had
      end

      # Whether a turn runs now. Its :after_turn hooks run inside it, so a thread
      # one of them starts can use this to wait for the end: a card shown before
      # then belongs to that turn's block.
      def turn_running? = !!@host.turn_running&.call

      # Whether #messages leaves out a running turn (a one-shot mid-turn), so
      # a plugin can say what its answer is about.
      def messages_partial? = !!@host.messages_partial&.call

      # The files whose text the session's system prompt holds now, as
      # absolute paths in prompt order (SystemPrompt#prompt_files): the
      # AGENTS.md chain (the work tree top down to the cwd), then the
      # appended files (append_system_prompt:, --append-system-prompt).
      # [] before the first build and after one that drops them (a model
      # or tools change). A Host without the member (a spec's) reads [].
      # @return [Array<String>] frozen
      def prompt_files
        Array(@host.prompt_files&.call || []).freeze
      end

      # Run +block+ as this plugin's handler for +event+: until it returns,
      # the helpers called on this thread act as the event's own. Nests (a
      # fire inside a handler gets its own event; the outer one is back
      # after it); threads the block starts don't inherit it.
      # @param event [Hash] the fire's event
      def with_event(event)
        events = (Thread.current[CURRENT_EVENTS] ||= {}.compare_by_identity)
        had = events.key?(self)
        previous = events[self]
        events[self] = event
        yield
      ensure
        if had
          events[self] = previous
        else
          events&.delete(self)
        end
      end

      # One line to the user, labelled by the plugin (in every UI by its
      # bundle's name). Every UI shows it, during a turn or between turns.
      # @param level [Symbol] :info or :warn
      def notify(text, level: :info, fallback_for: nil)
        if (helper = event_helper(:notify))
          helper.call(text.to_s, level: level, fallback_for: fallback_for)
        else
          @host.notify.call(text.to_s, level, @label, fallback_for: fallback_for)
        end
        nil
      end

      # A card in every UI: a title, a body (markdown in the web, plain
      # text in the terminal) and actions, each a command line the session
      # runs when the user picks it (docs/plugins.md, Cards). Showing a card
      # with an earlier card's id replaces that card.
      # @param actions [Array<Hash>] {label:, command:} ("/hello again")
      # @param level [Symbol] :info or :warn
      # @param id [String, nil] an earlier card's id to replace it
      # @param between_turns [Boolean] never a running turn's: shown outside
      #   the turn's block while one runs (from a thread of the plugin's own)
      # @param rows [Array<Hash>, nil] {title:, sub:}: a list to pick from,
      #   each row's buttons the actions with its index as +row:+ (up to 3
      #   a row, apart from the card's own 6)
      # @return [String] the card's id
      # @raise [ArgumentError] no title, a bad level or action
      def card(title:, body: "", actions: [], level: :info, id: nil, between_turns: false, rows: nil)
        shown = { source: @bundle, title: title, body: body, actions: actions, level: level, id: id }
        shown[:between_turns] = true if between_turns
        shown[:rows] = rows unless rows.nil?
        @host.card.call(**shown)
      end

      # A private command's answer as a reply (Reply, docs/plugins.md,
      # Commands): return it from the command's block. The rows, a warning,
      # a value shown once, and actions that send values and ask for fields
      # (each ask: resolved now against that command's params:). Only the
      # screen that asked gets it; a public command's reply is its error.
      # @param rows [Array<Hash>] {title:, note:, sub:, dot:, state:, group:}
      # @param actions [Array<Hash>] a card's {label:, command: | url:, row:,
      #   primary:} plus confirm:, open:, values:, ask:
      # @param secret [Hash, nil] {text:, label:, note:, qr:}
      # @return [Reply]
      # @raise [ArgumentError] a bad reply, an unknown command or param
      def reply(title: nil, body: nil, warn: nil, rows: [], actions: [], secret: nil)
        Reply.build(title: title, body: body, warn: warn, rows: rows, actions: actions, secret: secret,
                    commands: @host.commands&.call)
      end

      # The session's objectives (docs/internals/objectives.md), read now: the
      # newest list the conversation holds, an edit not yet absorbed over it.
      # Mid-turn a worker's conversation leaves the running turn's tool calls
      # out, so a move shows at the turn's end.
      # @return [Objectives::List] empty when the session has none (or there
      #   is no session yet); use its methods, not its class
      def objectives
        id = session_id
        return Objectives::List.new unless id

        Objectives.current(id, messages, state_dir: @host.state_dir&.call || Session.default_state_dir)
      end

      # A side answer (plan D7): one request to the session's current model
      # on its host, with no tools and thinking off. It writes nothing,
      # fires no hooks, and doesn't touch the conversation. It blocks until
      # the answer comes, so call it from an anytime command or your own
      # thread; with a local server that runs one request at a time it
      # waits for a running turn.
      # @param messages [Array<Hash>] the conversation to ask about
      #   (usually #messages); sent as a transcript without the system
      #   prompt, tool calls, tool output and thinking; an image is a line
      #   naming it
      # @param prompt [String] the question
      # @param system [String, nil] instructions (a short default)
      # @param timeout [Numeric] seconds
      # @param max_tokens [Integer, nil] the answer's limit (default
      #   ASK_MAX_TOKENS); an answer cut off ends with "…"
      # @param cancel [CancellationController, nil] cancelling it aborts
      #   the request
      # @param model [String, nil] a configured model ("host:id", an alias,
      #   or a model id one of the hosts lists) instead of the session's:
      #   keys stay chi's config, a plugin never names a URL or a key
      # @return [String] the answer ("" when the model said nothing)
      # @raise [ArgumentError] no prompt, or a +model+ that names nothing configured
      # @raise [ModelError] the request failed or timed out
      # @raise [ModelCancelled] +cancel+ was cancelled
      def ask_model(messages:, prompt:, system: nil, timeout: 120, max_tokens: nil, cancel: nil, model: nil)
        raise ArgumentError, "ask_model needs a prompt" if prompt.to_s.strip.empty?
        raise ArgumentError, "ask_model's model: is a String like \"host:id\"" unless model.nil? || (model.is_a?(String) && !model.strip.empty?)

        request = SideQuestion.request(messages: messages, prompt: prompt, system: system)
        limit = max_tokens.nil? ? ASK_MAX_TOKENS : Integer(max_tokens)
        @host.ask_model.call(request, timeout: Float(timeout), max_tokens: limit, cancel_controller: cancel,
                                      model: model&.strip, source: @bundle).to_s
      rescue IdleClient::SummarizeError => e
        raise ModelError, e.message
      rescue LLM::RequestCancelled
        raise ModelCancelled, "the request was cancelled"
      end

      # ctx.ask_model's answer limit when none is given.
      ASK_MAX_TOKENS = 1024

      # Ask System 1 this bundle's judgment (chi.judgment, docs/plugins.md,
      # Judgments) and wait, at most system_one.timeout_ms. A Stop of the
      # turn cuts an ask made for it. Off, no host, a failed backend or a
      # skip is a Result with no answers, never a raise.
      # @param name [String] as declared, without the bundle
      # @param state [String, Hash, Array] what the question is about; it
      #   goes to the System 1 host and is saved in the run as sent
      # @return [SystemOne::Judgments::Result] #answers, #p(id), #run_id,
      #   #audit?, #no_judgment?, #reason
      # @raise [ArgumentError] a judgment this bundle didn't declare, a bad
      #   state, or called in a :generation_progress handler, whose stream it
      #   would hold (use #judge_later)
      def judge(name, state:)
        event = Thread.current[CURRENT_EVENTS]&.[](self)
        if event.is_a?(Hash) && event[:type] == :generation_progress
          raise ArgumentError, "ctx.judge would hold the stream in a :generation_progress handler; use ctx.judge_later"
        end

        judgment_layer.judge(judgment_name(name), state: state, context: self, cancel_controller: http_cancel_controller)
      end

      # #judge off this thread: the run's id comes back at once and the block
      # gets the Result later, on another thread, always once. So its ctx.*
      # act on the session as it is then, not this handler's event. While
      # this judgment's last judge_later still runs, nothing is asked: a
      # skipped run, and the block gets a Result with no answers.
      # @return [String, nil] the run's id; nil when no run will be saved (off,
      #   no host, runs off, a scratch session, a participant's turn)
      # @raise [ArgumentError] a judgment this bundle didn't declare, a bad state
      def judge_later(name, state:, &)
        judgment_layer.later(judgment_name(name), state: state, context: self, &)
      end

      # What came of this bundle's judgments' runs: #label, #acted.
      # @return [Judgments]
      def judgments
        @judgments ||= Judgments.new(-> { judgment_layer }, bundle: @bundle)
      end

      # Other sessions: fork one from a conversation, send one a message,
      # read one, list this project's (Sessions).
      # @return [Sessions]
      def sessions
        @sessions ||= Sessions.new(@host, project: -> { project })
      end

      # The bundle's secrets: tokens kept apart from its data files
      # (Secrets, docs/plugins.md).
      # @return [Secrets]
      def secrets
        @secrets ||= Secrets.new(@host.secrets_store.call(@bundle))
      end

      # The bundle's own chips in the web's session bar (Chips,
      # docs/plugins.md): set, remove, list.
      # @return [Chips]
      def chips
        @chips ||= Chips.new(@bundle, -> { @host.chips&.call })
      end

      # Core's grants for this session (SessionGrants, docs/plugins.md,
      # Grants): list, usage, terms, invite, set_cap, revoke. A refusal is a
      # CommandError: the command's error answer.
      # @return [SessionGrants]
      def grants
        @grants ||= SessionGrants.new(@bundle, -> { @host.grants&.call })
      end

      # The words of the bundle's view: panels' chips in the web's session
      # bar, and the poke that makes an open one ask again (PanelWords,
      # docs/plugins.md, Panels): set, refresh, remove, list.
      # @return [PanelWords]
      def panels
        @panels ||= PanelWords.new(@bundle, -> { @host.panels&.call }, names: -> { @host.panel_names&.call(@bundle) })
      end

      # Send the session's owner to an address and get back the address the
      # browser was sent to (SignIn, docs/plugins.md, Sign-in): a card with
      # +button+, a loopback listener, /callback for a browser elsewhere.
      # Returns at once: wait on the flow (#wait) on a thread of your own.
      # A one-shot run and a :generation_progress handler ask no one: the
      # flow is :stopped already, with no card and no port. No Stop ends it
      # unless +cancel+ is given: a controller it polls (ctx.cancel_controller
      # read on the calling thread: a tool's is its turn's), cancelled → the
      # flow ends :cancelled.
      # @yieldparam redirect_uri [String] "http://127.0.0.1:<port><path>"
      # @yieldreturn [String] the address to send the user to (http(s))
      # @return [SignIn]
      # @raise [ArgumentError] no block, a timeout outside 60..900, a taken
      #   port, a bad path or address (one without state), a cancel: that isn't a controller
      def sign_in(title:, button: "Open sign-in page", timeout: SignIn::DEFAULT_TIMEOUT, port: nil,
                  path: SignIn::DEFAULT_PATH, cancel: nil, &build)
        raise ArgumentError, "ctx.sign_in needs a block that builds the address" unless build

        SignIn.check_options!(timeout: timeout, path: path, cancel: cancel)
        event = Thread.current[CURRENT_EVENTS]&.[](self)
        stream = event.is_a?(Hash) && event[:type] == :generation_progress
        return SignIn.stopped(bundle: @bundle, title: title.to_s) if frontend == :one_shot || stream || @host.sign_in.nil?

        @host.sign_in.call(@bundle, title: title.to_s, button: button.to_s, timeout: timeout, port: port, path: path,
                                    cancel: cancel, &build)
      end

      # An HTTP client for calling services (Http, docs/plugins.md). A call
      # made for the turn (a tool, a handler) stops when the turn is stopped;
      # one from a command, a service or your own thread has only its
      # timeout unless it passes cancel:.
      # @return [Http]
      def http
        @http ||= Http.new(bundle: @bundle, transport: @http_transport,
                           cancel_lookup: -> { http_cancel_controller })
      end

      # This session's attached context: attach a URL or a command, list,
      # read this project's latest texts (AttachedContext).
      # @return [AttachedContext]
      def context
        @context ||= AttachedContext.new(@host, bundle: @bundle, project: -> { project })
      end

      # The panes where agents' own UIs run (Samagotchi::Panes: kitty
      # windows), read now from the config; #open(in: :pane) opens next to
      # this session's attached chi terminal. #show moves the user's screen,
      # so it runs only in a command they typed (#user_typed?).
      # @return [Panes]
      def panes = Panes.new(session_id: session_id)

      # This session's peers: a pairing and a peer's messages (Peers).
      # @return [Peers]
      def peers
        @peers ||= Peers.new(@host, continues: -> { continues })
      end

      # A single-select question through the question flow. Inside a
      # stream hook's handler (generation_progress) it asks no one (nil).
      # @param effects [Hash{String => Symbol}, nil] what an option does, by
      #   its label, for a parent agent's answer (Guardrails::ParentPolicy):
      #   :spend (more time or money: a Continue), :permit (one call),
      #   :permit_wide, :deny (a Stop); a label left out is a plain :answer.
      #   Tag every option that spends or permits.
      # @return [Hash, nil] {selected:, freeform:, selected_indices:}, or nil
      #   (no one to ask, cancelled, bad options or effects)
      def ask_user(question:, options:, header: nil, allow_freeform: false, effects: nil)
        if (helper = event_helper(:ask_user))
          tags = effects.nil? ? {} : { effects: effects }
          return helper.call(question: question, options: options, header: header, allow_freeform: allow_freeform, **tags)
        end

        @host.ask_user.call(HookQuestion.new(question: question, options: options, header: header,
                                             allow_freeform: allow_freeform, hook: @label, effects: effects))
      end

      # Whether the running turn was cancelled (a long tool should stop).
      def cancelled? = !!@host.cancelled.call

      # The CancellationController ctx.cancelled? reads on this thread: inside
      # an init task the task's own (chi shutting down), else the running
      # turn's; nil when neither. Read it on the thread that does the work and
      # hand it on (ctx.http's cancel:, a thread of yours that polls it): on
      # another thread the answer is that thread's. Unlike ctx.http's default
      # it is the turn's inside a service's start block too.
      # @return [CancellationController, nil]
      def cancel_controller = @host.current_cancel&.call

      # Put +text+ into the running turn, as a user's steering does: at the
      # loop's next boundary (after the tool calls in flight) it joins the
      # conversation as its own user message, shown in every UI as a nudge
      # from this bundle. It never starts a turn. True means queued: if the
      # model answers first, or the turn ends, it is dropped (logged).
      # Callable from a handler (false from after_turn / session_end), a
      # command (an anytime one runs beside the turn) or your own thread.
      # @return [Boolean] whether a turn was running and the text queued
      def steer(text)
        helper = event_helper(:steer)
        return !!helper.call(text.to_s) if helper

        !!@host.steer&.call(text.to_s, @label)
      end

      # Stop the running turn, after a notice with +reason+. From a
      # before_tool_call handler it also denies the pending call; from
      # after_turn / session_end it does nothing (false).
      # @return [Boolean] whether a running turn was stopped now
      def stop_turn(reason)
        helper = event_helper(:stop_turn)
        return !!helper.call(reason.to_s) if helper

        !!@host.stop_turn&.call(reason.to_s, @label)
      end

      # Cut the generation that is streaming: the turn goes on and the
      # model is asked again (retry.empty_answer), or with no retry left
      # the turn ends as cancelled (hook). Shows nothing: post your own
      # notice. From after_turn / session_end it does nothing (false).
      # @return [Boolean] whether a streaming generation was cut now
      def stop_generation(reason)
        helper = event_helper(:stop_generation)
        return !!helper.call(reason.to_s) if helper

        !!@host.stop_generation&.call(reason.to_s, @label)
      end

      private

      # +list+ up to the end of the turn +turn_id+ (#messages through:).
      # The turn's last model message is its answer: one marked hidden
      # (LLMContextView.side) is hidden from the model, also when a dropped
      # one left an earlier message of the turn as the last with text.
      def through_turn(list, turn_id)
        # On use, as #speaker's: the testing kit's file budget.
        require_relative "../llm_context_side"
        turn = AnswerTail.turn_slice(list, turn_id) unless turn_id.empty?
        answer = turn&.reverse_each&.find do |message|
          AnswerTail.answer?(message) || (LLMContextView.hidden?(message) && %w[model assistant].include?(message[:role].to_s))
        end
        raise CommandError, "that answer is no longer in this conversation" unless answer
        raise CommandError, "that answer is hidden from the model" if LLMContextView.hidden?(answer)

        list[0..(list.index { |message| message.equal?(turn.last) })]
      end

      def judgment_layer
        @host.judgments&.call or raise ArgumentError, "this chi has no judgments (plugins: false)"
      end

      def judgment_name(name) = "#{@bundle}.#{name}"

      # Whether this plugin's handler runs on this thread (#with_event).
      def in_handler? = !!Thread.current[CURRENT_EVENTS]&.key?(self)

      # Whether this plugin's command runs on this thread (#as_command).
      def in_command? = !!Thread.current[CURRENT_COMMANDS]&.key?(self)

      # The controller a ctx.http call without cancel: stops with: nil inside
      # a service's start block, even on the turn's thread.
      def http_cancel_controller
        Service.starting? ? nil : @host.cancel_controller&.call(handler: in_handler?)
      end

      # The event[:x] helper of the event this plugin's handler runs for on
      # this thread, or nil (not in a handler).
      def event_helper(name)
        event = Thread.current[CURRENT_EVENTS]&.[](self)
        helper = event[name] if event.is_a?(Hash)
        helper.respond_to?(:call) ? helper : nil
      end

      # The session's file as saved, nil without an id or a file.
      def saved_session
        id = session_id
        return nil unless id

        Session.load(id, state_dir: @host.state_dir&.call || Session.default_state_dir)
      rescue ArgumentError
        nil
      end

      # The session's own values for this bundle ({} without any; nil when
      # the Host couldn't tell them, so #settings can retry).
      def session_values(id)
        values = @host.setup&.call&.settings&.bundles
        values.is_a?(Hash) ? values.fetch(@bundle, {}) : {}
      rescue StandardError => e
        unless (@session_settings_unread ||= {}).key?(id)
          @session_settings_unread[id] = true
          @log.warn("session_settings_unread", error: "#{e.class}: #{e.message}")
        end
        nil
      end

      def overlay(config, values)
        values.empty? ? config : deep_freeze(config.merge(values))
      end

      def deep_freeze(value)
        case value
        when Hash then value.to_h { |k, v| [deep_freeze(k), deep_freeze(v)] }.freeze
        when Array then value.map { |v| deep_freeze(v) }.freeze
        when String then value.dup.freeze
        else value
        end
      end
    end
  end
end
