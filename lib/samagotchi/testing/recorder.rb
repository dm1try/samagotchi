# frozen_string_literal: true

require_relative "../plugin/card"
require_relative "../plugin/context"
require_relative "../guardrails/parent_policy"
require_relative "../hook_question"
require_relative "judgments"
require "time"

module Samagotchi
  # ctx.chips' store, loaded with the first Recorder: the kit's load stays under its file budget
  # (spec/samagotchi/testing/sandbox_spec.rb).
  autoload :SessionChips, File.expand_path("../session_chips", __dir__)

  module Testing
    # A line to the user (ctx.notify, event[:notify]); +hook+ is the
    # plugin's label ("plugin.rb (bundle x)").
    Notice = Data.define(:text, :level, :hook, :fallback_for)
    # Text put into the running turn (ctx.steer, event[:steer]).
    Steer = Data.define(:text, :hook)
    # A ctx.load_tools call: the names given, and the bundle.
    ToolLoad = Data.define(:names, :bundle)
    # A stop_turn or stop_generation (+kind+ :turn or :generation).
    Stop = Data.define(:kind, :reason, :hook)
    # An ask_model request: the request Context built (SideQuestion), its
    # limits, cancel controller and the model: it named (nil: the session's;
    # the kit doesn't check it against any hosts), and +source+, the asking
    # bundle's name (what chi counts its side request under).
    ModelRequest = Data.define(:request, :timeout, :max_tokens, :cancel, :model, :source) do
      def initialize(source: nil, **) = super
    end

    # What a bundle did at chi's edges, for a test to read: the Engine side
    # of its Context (Testing::Host) and the hook runtime (Testing::Runtime)
    # land here, file hooks and plugin hooks in the same lists. It also
    # holds what those edges answer: queued ask_user / ask_model answers and
    # the session's values (#values), read at each call.
    class Recorder
      # The session values a Host reads when the test sets none.
      DEFAULTS = {
        session_id: "test-session", cwd: nil, messages: [], messages_partial: false, model_name: "test:model",
        model_key: "model", toolkit: "full", declared_tools: nil, frontend: :worker, scratch: false, setup: nil,
        prompt_files: [], cancelled: false, state_dir: nil, running: true, toolkit_staged: true, load_tools_staged: nil,
        # ctx.cost: nil (zero), a Float (reported USD), a Hash of the parts
        # (reported:, estimated:, side:, known:) or a callable giving one.
        cost: nil,
        # ctx.usage: nil (zero), a Hash of the parts (turns:, tool_calls:,
        # tool_calls_by_tool:, steps:, active_ms:, tool_ms_by_tool:) or a
        # callable giving one.
        usage: nil,
        # ctx.turn_author and the hooks' author: (a participant's "p:<id>"), nil for the owner.
        turn_author: nil,
        # ctx.turn_interactive?: the running turn is the owner's from a web tab
        # or a TUI (false: a schedule's, a delegate's, a wake turn, chi send's).
        turn_interactive: true,
        # ctx.cache_confirm: whether the session has a model reply (a cache
        # to restart), and the context size its confirm names (nil: none).
        history: false, context_tokens: nil,
        # ctx.model_names: nil gives model_name and its id without the host.
        model_names: nil,
        # ctx.secrets: seeds its in-memory store ({"name" => "value"}); a
        # set replaces what it holds. bundle.secrets reads it.
        secrets: nil,
        # ctx.conversation's list (engine-format entries, symbol keys, the
        # system head first): a hook of a running turn edits it in place,
        # a command (and a hook with running: false) on a copy that
        # replaces it. bundle.conversation reads it.
        conversation: [],
        # ctx.projects: frozen rows supplied by the test, [] by default.
        projects: [].freeze
      }.freeze

      attr_reader :sign_ins, :notices, :cards, :steers, :stops, :questions, :model_requests, :toolkit_uses, :tool_loads, :answers,
                  :model_answers, :values, :edit_asks, :edit_answers

      def initialize(**values)
        unknown = values.keys - DEFAULTS.keys
        raise ArgumentError, "unknown host values: #{unknown.join(", ")}" unless unknown.empty?

        @values = DEFAULTS.merge(values)
        @secrets = Plugin::Secrets::MemoryStore.new
        @secrets.replace(@values[:secrets] || {})
        @chips = SessionChips::Memory.new
        @panels = SessionChips::Memory.new
        @notices = []
        @sign_ins = []
        @cards = []
        @steers = []
        @stops = []
        @questions = []
        @model_requests = []
        @toolkit_uses = []
        @tool_loads = []
        @answers = []
        @model_answers = []
        @edit_asks = []
        @edit_answers = []
        @mutex = Mutex.new
      end

      # Change session values (cwd:, messages:, running:, cancelled: …).
      def set(**values)
        unknown = values.keys - DEFAULTS.keys
        raise ArgumentError, "unknown host values: #{unknown.join(", ")}" unless unknown.empty?

        @mutex.synchronize { @values.merge!(values) }
        @secrets.replace(values[:secrets] || {}) if values.key?(:secrets)
        self
      end

      # ctx.secrets' store: in memory, the one for the bundle under test.
      # @return [Plugin::Secrets::MemoryStore]
      attr_reader :secrets

      # ctx.chips' store: in memory, the session's (#all by bundle; #writes
      # counts the changes written). Nothing on disk.
      # @return [SessionChips::Memory]
      attr_reader :chips

      # ctx.panels' store: in memory, the session's panel words (#all by
      # bundle; #writes counts the changes written).
      # @return [SessionChips::Memory]
      attr_reader :panels

      # ctx.grants' store: in memory (GrantsDouble), the session's, made at
      # the first ask.
      # @return [GrantsDouble]
      def grants = @mutex.synchronize { @grants ||= GrantsDouble.new(self) }

      def [](key) = @mutex.synchronize { @values.fetch(key) }

      # ctx.judge and ctx.judge_later's System 1 (Testing::Judgments).
      # @return [Judgments]
      def judgments = @mutex.synchronize { @judgments ||= Judgments.new(self) }

      # Only stop_turn's, or only stop_generation's.
      def turn_stops = stops.select { |stop| stop.kind == :turn }
      def generation_stops = stops.select { |stop| stop.kind == :generation }

      def notify(text, level, hook, fallback_for)
        record(@notices, Notice.new(text: text.to_s, level: level, hook: hook, fallback_for: fallback_for))
        nil
      end

      # Checked as chi's cards are (Plugin::Card.build); the id it shows. A
      # card shown with between_turns: true is recorded with it.
      def card(between_turns: false, **fields)
        card = Plugin::Card.build(**fields)
        card = card.merge(between_turns: true) if between_turns
        card.freeze
        record(@cards, card)
        card[:id]
      end

      # The port a kit flow's redirect_uri names: none is opened.
      SIGN_IN_PORT = 53_682

      # ctx.sign_in, as chi starts one (Engine#start_sign_in) but with no
      # port opened: the card with its button, the flow listed in
      # #sign_ins; Bundle#complete_sign_in / #fail_sign_in settle it. An
      # ending without a callback replaces its card as chi does.
      # @return [Plugin::SignIn]
      def sign_in(bundle, title:, button:, timeout:, port:, path:, cancel: nil, &build)
        redirect_uri = "http://127.0.0.1:#{port || SIGN_IN_PORT}#{path}"
        flow = Plugin::SignIn.new(bundle: bundle, title: title, button: button, timeout: timeout, listener: nil,
                                  redirect_uri: redirect_uri, cancel: cancel,
                                  on_settle: lambda { |settled, outcome|
                                    ended = Plugin::SignIn.ended_card(settled, outcome)
                                    card(source: bundle, level: :info, **ended) if ended
                                  })
        address = yield(redirect_uri).to_s.strip
        id = Plugin::Card.build(source: bundle, title: title, body: "", actions: [{ label: button, url: address }],
                                level: :info, id: nil)[:id]
        flow.started(address, id)
        card(source: bundle, title: title, body: Plugin::SignIn::PASTE_LINE, actions: [{ label: button, url: address }],
             level: :info, id: id)
        record(@sign_ins, flow)
        flow
      end

      def steer(text, hook)
        return false unless self[:running]

        record(@steers, Steer.new(text: text.to_s, hook: hook))
        true
      end

      def stop(kind, reason, hook)
        return false unless self[:running]

        record(@stops, Stop.new(kind: kind, reason: reason.to_s, hook: hook))
        true
      end

      # The next queued answer (#answers), nil with none (no one to ask).
      # Effects chi would refuse (a label the options don't have, an
      # unknown effect: Guardrails::ParentPolicy.option_tags) ask no one, as
      # in chi: nil, nothing recorded, no answer taken.
      # @param question [HookQuestion] recorded as asked (#questions; its
      #   effects as the bundle gave them: label => effect, nil for none)
      def ask_user(question)
        return nil if Guardrails::ParentPolicy.option_tags(question.options, question.effects) == false

        record(@questions, question)
        answer = @mutex.synchronize { @answers.shift }
        answer.respond_to?(:call) ? answer.call(@questions.last) : answer
      end

      # A ctx.conversation card (rule llm-context-edit or llm-context-wipe):
      # the Verdict recorded (#edit_asks), settled by the next queued answer
      # (#edit_answers: :allow, anything else or none a Deny).
      # @return [Guardrails::Verdict]
      def edit_ask(verdict)
        record(@edit_asks, verdict)
        answer = @mutex.synchronize { @edit_answers.shift }
        return verdict.settle!(:allow, decided_by: "user") if answer == :allow

        verdict.settle!(:deny, decided_by: "user", note: "The user denied it.")
      end

      # The next queued model answer (#model_answers): a String, an
      # exception to raise, or a callable given the ModelRequest. None left:
      # Plugin::ModelError, as an unreachable model.
      def ask_model(request, timeout:, max_tokens:, cancel_controller:, model: nil, source: nil)
        entry = ModelRequest.new(request: request, timeout: timeout, max_tokens: max_tokens, cancel: cancel_controller,
                                 model: model, source: source)
        record(@model_requests, entry)
        answer = @mutex.synchronize { @model_answers.empty? ? :none : @model_answers.shift }
        raise Plugin::ModelError, "no model answer queued (bundle.model_answers << \"text\")" if answer == :none
        raise answer if answer.is_a?(Exception) || (answer.is_a?(Class) && answer <= Exception)

        answer.respond_to?(:call) ? answer.call(entry) : answer
      end

      # ctx.load_tools: recorded; every name is staged unless the test set
      # load_tools_staged: (a list: those only).
      def load_tools(names, bundle)
        record(@tool_loads, ToolLoad.new(names: names, bundle: bundle))
        staged = self[:load_tools_staged]
        staged ? names & Array(staged) : names
      end

      # ctx.use_toolkit: +known+ the toolkits chi and the plugins declare.
      # Staged (toolkit_staged:, true by default), the session is on it at
      # once, as chi saves it on the session (ToolkitBinding#use).
      def use_toolkit(name, known)
        raise ArgumentError, "no toolkit named #{name}" unless known.include?(name)

        record(@toolkit_uses, name)
        return false unless self[:toolkit_staged]

        set(toolkit: name)
        true
      end

      private

      def record(list, item)
        @mutex.synchronize { list << item }
      end
    end

    # ctx.grants' store in the kit (core's is Plugin::SessionGrants::Store):
    # rows a test seeds (#add), every call recorded (#calls), and an
    # invite that gives a fixed link (LINK). ctx.grants checks the values
    # first, as chi does; a test sets what #terms and #usage answer.
    #
    #   id = bundle.recorder.grants.add(name: "Alex", last_used_at: Time.now - 30)
    #   bundle.recorder.grants.terms = { warning: "…", identity_header: "X-Email" }
    class GrantsDouble
      LINK = "https://chi.test/p/LINK-SHOWN-ONCE"
      DAY = 24 * 60 * 60

      # @return [Array<Array>] [:invite, {name:, ttl:, cap:, identity:}],
      #   [:cap, id, dollars], [:revoke, id], in order
      attr_reader :calls
      # usage: {id => {turns:, cost:}}; terms: {warning:, identity_header:};
      # local_only: what an invite's local_only? says.
      attr_writer :usage, :terms, :local_only

      def initialize(recorder)
        @recorder = recorder
        @rows = []
        @calls = []
        @usage = {}
        @terms = { warning: "test: a participant's turns act in this session with its tools.", identity_header: nil }
        @local_only = false
        @next = 0
        @mutex = Mutex.new
      end

      def inspect = "#<#{self.class.name} #{@rows.size} rows>"

      # One as the store keeps them (state "active", "revoked", "expired"
      # or "outdated"; times as Time or ISO 8601).
      # @return [String] their id (p_ and 8 hex)
      def add(name:, state: "active", cap: 2.0, expires_at: Time.now + (7 * DAY), last_used_at: nil, revoked_by: nil,
              identity: nil)
        @mutex.synchronize do
          id = format("p_%08x", @next += 1)
          @rows << { id: id, session_id: @recorder[:session_id], name: name, state: state.to_s, cap: cap.to_f,
                     expires_at: iso(expires_at), last_used_at: iso(last_used_at), revoked_by: revoked_by,
                     identity: identity }
          id
        end
      end

      # Every row now, in the store's public form.
      def rows = @mutex.synchronize { @rows.map(&:dup) }

      def list = rows

      def usage = @mutex.synchronize { @usage.dup }

      def terms = @mutex.synchronize { @terms.dup }

      def invite(name:, ttl:, cap:, identity:)
        @mutex.synchronize { @calls << [:invite, { name: name, ttl: ttl, cap: cap, identity: identity }] }
        id = add(name: name, cap: cap || 2.0, expires_at: Time.now + (ttl || (7 * DAY)), identity: identity)
        { grant: rows.find { |row| row[:id] == id }, link: LINK, local_only: @local_only }
      end

      def cap(id, dollars)
        @mutex.synchronize do
          @calls << [:cap, id, dollars]
          row = @rows.find { |item| item[:id] == id && item[:state] == "active" }
          raise Plugin::CommandError, "no active participant #{id} in this session" unless row

          row[:cap] = dollars.to_f
          row.dup
        end
      end

      def revoke(id)
        @mutex.synchronize do
          @calls << [:revoke, id]
          hit = @rows.select { |row| row[:state] == "active" && (id.nil? || row[:id] == id) }
          hit.each { |row| row.merge!(state: "revoked", revoked_by: "owner") }
          hit.map(&:dup)
        end
      end

      private

      def iso(time) = time.is_a?(Time) ? time.utc.iso8601 : time
    end
  end
end
