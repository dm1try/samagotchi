# frozen_string_literal: true

require "yaml"
require_relative "../bundle_manifest"
require_relative "../cancellation_controller"
require_relative "../engine"
require_relative "../memory_bundle/installer"
require_relative "../paths"
require_relative "../session"
require_relative "../session_commands"
require_relative "../turn_flow"
require_relative "bundle"
require_relative "fake_http"
require_relative "recorder"
require_relative "sandbox"
require_relative "scripted_model"
require_relative "sessions"

module Samagotchi
  module Testing
    # A session that runs whole turns with the bundle at +dir+ in it: the
    # bundle is installed into the sandbox as `chi bundle install` does (it
    # refuses a sha256 that doesn't match and a requires_chi this chi doesn't meet)
    # and loaded by a real Engine, as a worker's. The test writes what the
    # model answers; chi's own loop, tools, hooks, guardrails and
    # conversation do the rest. No model, no network.
    #
    #   session = start_session(File.expand_path("..", __dir__))   # Helpers: closed after the test
    #   session.turn("run the specs", answers: [{ tool: "execute", args: { command: "rspec" } }, "done"])
    #   session.steers.map(&:text)
    #
    # The tools are real: a scripted `execute` runs its command on this
    # machine (a fake one: sandbox.fake_executable).
    # Autoloaded by helpers.rb: only a test that runs a turn loads the Engine.
    class LiveSession
      # The turn and its script don't fit: the model was asked more often
      # than answers: has answers, answers were left over, or the turn asked
      # the user, whom a test doesn't have.
      class Unscripted < StandardError; end

      # What the model was sent in one ask. messages: { role:, content:,
      # tool_calls: }, the content as plain text, a call as { tool:, args: };
      # tools: the declared tools' names.
      Request = Data.define(:messages, :tools)

      # The Engine with a bundle's edges to the outside on the kit's doubles:
      # ctx.http, ctx.sessions and ctx.ask_model.
      class KitEngine < Engine
        def initialize(recorder:, edges:, **)
          @kit_recorder = recorder
          @kit_edges = edges
          super(**)
        end

        private

        def plugin_edges = @kit_edges

        def ask_side_model(request, timeout:, max_tokens:, cancel_controller:, model: nil, source: nil, whole: false)
          text = @kit_recorder.ask_model(request, timeout: timeout, max_tokens: max_tokens, cancel_controller: cancel_controller,
                                                  model: model, source: source)
          whole ? IdleClient::Summary.new(text: text, model: ScriptedModel::NAME) : text
        end
      end
      private_constant :KitEngine

      ANSWER_KEYS = [%i[text thinking], %i[tool args]].freeze
      private_constant :ANSWER_KEYS

      # How long #command waits for a command's thread before saying it hung.
      COMMAND_TIMEOUT = 10

      # @param dir [String] the bundle's folder (its manifest.yml)
      # @param settings [Hash] config.yml `bundles: <name>:`, added to what
      #   sandbox.config wrote
      # @param messages [Array<Hash>] the conversation before the first turn,
      #   in chi's message shape
      # @param sandbox [Sandbox, nil] default Sandbox.current, else one of its
      #   own, left at #close
      # @return [LiveSession] #close it
      # @raise [MemoryBundle::Installer::InstallError] what the install refused
      # @raise [RuntimeError] the plugin didn't load: chi's own words
      def self.start(dir, settings: {}, messages: [], sandbox: nil)
        new(dir, settings: settings, messages: messages, sandbox: sandbox)
      end

      # @return [FakeHttp] what answers ctx.http (stub, requests, unmatched)
      attr_reader :http
      # @return [Sessions] ctx.sessions, recorded and scripted
      attr_reader :sessions

      # @api private (.start)
      def initialize(dir, settings:, messages:, sandbox:)
        @own_sandbox = sandbox.nil? && Sandbox.current.nil?
        @sandbox = sandbox || Sandbox.current || Sandbox.enter
        @http = FakeHttp.new
        @sessions = Sessions.new
        @cards = []
        @notices = []
        @requests = []
        @asked = []
        @mutex = Mutex.new
        install(File.expand_path(dir), Sandbox.stringify(settings))
        in_folder { start(messages) }
      rescue Exception # rubocop:disable Lint/RescueException -- leave the sandbox it entered, whatever failed
        shut_down
        raise
      end

      # Run one turn to its end. Each time the model is asked it gives the
      # next of +answers+: "text", { text:, thinking: } or { tool:, args: }.
      # @return [String, nil] the answer's text, nil for a stopped turn
      # @raise [Unscripted] too few or too many answers (a stopped turn may
      #   leave some), or the turn asked the user
      # @raise [HookFailed] a hook raised (chi logs it and goes on)
      def turn(prompt, answers:)
        raise ArgumentError, "the session is closed" unless @engine

        raise_asked!
        script = Array(answers).map { |answer| answer_of(answer) }
        @model.script(script)
        result = run(prompt)
        return nil if result.canceled?

        used = @model.used
        raise Unscripted, "#{used} of #{script.size} answers #{used == 1 ? "was" : "were"} used" if used < script.size

        result.text
      end

      # A line the user types, between turns or from a callable answer while a
      # turn runs: chi's own command road (SessionCommands) on a thread of its
      # own, as a worker runs an anytime command. It returns when the command did.
      # @return [String, Plugin::Reply, nil] what the user is told
      # @raise [ArgumentError] not the bundle's command, or one a turn holds back
      # @raise [RuntimeError] the command failed: chi's own words
      # @raise [Unscripted] the command asked the user; between turns it is drained,
      # mid-turn it remains for turn/close
      def command(line)
        raise ArgumentError, "the session is closed" unless @engine

        entry = @engine.command_registry.lookup(line)
        raise ArgumentError, "no bundle command matches #{line.inspect}" if entry.nil? || entry.source == "core"
        if @controller && !entry.private_command && entry.mid_turn_for(line) != :anytime
          raise ArgumentError, "#{entry.name} is no anytime command: chi doesn't run it while a turn runs"
        end

        run_command = lambda do
          thread = if entry.private_command
                     # A worker runs private commands on spawn_private, a turn running or not.
                     @engine.spawn_private(limit: 1, deliver: ->(result) { result }) do
                       @engine.running_anytime { @commands.run(line, confirm: false) }
                     end
                   else
                     @engine.spawn_anytime(entry.name) do
                       @engine.running_anytime { @commands.run(line, confirm: false) }
                     end
                   end
          raise "#{entry.name} is already running" unless thread
          raise "#{entry.name} did not finish within #{COMMAND_TIMEOUT} seconds" unless thread.join(COMMAND_TIMEOUT)

          result = thread.value
          # Between turns, report and drain the question once. Mid-turn, leave it
          # recorded for turn/close, even if the callable rescued this error and
          # supplied the final answer.
          raise_asked!(drain: @controller.nil?)
          raise result.output if result.status == :error

          result.reply || result.output
        end
        # The turn already runs in the session's folder; a between-turns call
        # needs the same folder for its handler.
        @controller ? run_command.call : in_folder { run_command.call }
      end

      # The conversation, in chi's message shape.
      # @return [Array<Hash>]
      def messages = @session.messages

      # The texts hooks put into the turns (ctx.steer), as the conversation
      # has them; #hook is the bundle's name, the conversation keeps no more.
      # @return [Array<Steer>]
      def steers
        messages.select { |message| message[:kind].to_s == "steer" }.map { |message| Steer.new(text: message[:content], hook: message[:source]) }
      end

      # Every card shown, as Bundle#cards, with :in_turn (false: between turns).
      # @return [Array<Hash>]
      def cards = @mutex.synchronize { @cards.dup }

      # Every line shown to the user (ctx.notify), as Bundle#notices: chi's
      # own lines too, whose #hook isn't the bundle's.
      # @return [Array<Notice>]
      def notices = @mutex.synchronize { @notices.dup }

      # What the model was sent, one per ask, over all turns.
      # @return [Array<Request>]
      def requests = @requests.dup

      # Queue ctx.ask_model answers: a String, an exception, or a callable.
      def model_answers = @recorder.model_answers

      # Every ctx.ask_model request (ModelRequest).
      def model_requests = @recorder.model_requests

      # End the session as a worker leaving does (its services stop), and
      # leave the sandbox it entered. Again: nothing.
      # @raise [Unscripted] a question asked between turns, which no turn told
      def close
        shut_down
        raise_asked!
      end

      private

      def install(dir, settings)
        name = BundleManifest.read(dir: dir).name
        path = File.join(Paths.config_home, Paths::APP_DIR, "config.yml")
        config = (YAML.safe_load_file(path) if File.file?(path)) || {}
        bundles = config["bundles"] || {}
        @sandbox.config(config.merge("bundles" => bundles.merge(name => (bundles[name] || {}).merge(settings)))) unless settings.empty?
        MemoryBundle::Installer.new(source: dir, name: name, scope: "system", refuse_mismatch: true,
                                    shipped_dir: File.dirname(File.realpath(dir))).run
      end

      # As a worker starts: the Engine, its session, the events of the load,
      # then the init tasks.
      def start(messages)
        @session = Session.new_session(mode: "assist", model_name: ScriptedModel::NAME, working_directory: @sandbox.work_dir)
        @session.messages = messages.map(&:dup)
        @recorder = Recorder.new(session_id: @session.id, cwd: @sandbox.work_dir, model_name: ScriptedModel::NAME)
        @model = ScriptedModel.new(on_ask: method(:note_ask), unscripted: method(:too_few))
        @engine = KitEngine.new(recorder: @recorder, edges: { http_transport: @http.wire, sessions: @sessions }, client: ScriptedModel::Server.new,
                                host_registry: ScriptedModel::Registry.new(@model), model_name: ScriptedModel::NAME)
        failed = [@engine.guardrail_failures.message, @engine.plugin_failures.message].compact
        raise failed.join("; ") if failed.any?

        @engine.interface = :worker
        @engine.set_question_sync_handler { |question| nobody_to_ask(question) }
        @engine.subscribe(observer: ->(event) { note(event) })
        @engine.session = @session
        turn_flow = TurnFlow.new(engine: @engine)
        @commands = SessionCommands.new(engine: @engine, turn_flow: turn_flow, default_model: ScriptedModel::NAME,
                                        registry: @engine.command_registry,
                                        save: ->(session) { session.save(state_dir: @engine.session_state_dir) })
        save
        @engine.announce_load_events!
        @engine.start_init_tasks!
      end

      # @return [LLM::ModelResult]
      def run(prompt)
        failures = []
        @controller = CancellationController.new
        Hooks.capture_failures(failures) { in_folder { @engine.run_turn(@session, prompt, cancel_controller: @controller) } }
      ensure
        @controller = nil
        save
        # Over what the turn itself raised: that is what came of it.
        raise HookFailed, failures if failures.any?

        raise_asked!
      end

      # The tools and the prompt read the process's folder, a worker's own.
      def in_folder(&) = Dir.chdir(@sandbox.work_dir, &)

      def save = @session.save(state_dir: @engine.session_state_dir)

      def note(event)
        case event[:type]
        when :card then @mutex.synchronize { @cards << event.except(:type, :event_seq).freeze }
        when :hook_notice
          notice = Notice.new(**Notice.members.to_h { |member| [member, event[member]] })
          @mutex.synchronize { @notices << notice }
        end
      end

      # A question's or an approval's answer (Engine#set_question_sync_handler):
      # none, and the turn is stopped, so that no test waits for one.
      def nobody_to_ask(question)
        @mutex.synchronize { @asked << question[:question].to_s }
        @controller&.cancel!(:manual)
        nil
      end

      def raise_asked!(drain: true)
        asked = @mutex.synchronize { drain ? @asked.slice!(0..) : @asked.dup }
        raise Unscripted, "the bundle or the model asked the user, and a test has nobody to answer: #{asked.join("; ")}" if asked.any?
      end

      def too_few(ask, answers)
        ordinal = { 1 => "st", 2 => "nd", 3 => "rd" }.fetch(ask % 100 / 10 == 1 ? 0 : ask % 10, "th")
        raise Unscripted, "the model was asked a #{ask}#{ordinal} time in this turn, and answers: has #{answers}"
      end

      def answer_of(answer, from_callable: false)
        return { text: answer } if answer.is_a?(String)

        if answer.respond_to?(:call)
          raise ArgumentError, "an answer callable returned a callable" if from_callable

          return -> { answer_of(answer.call, from_callable: true) }
        end
        return answer if answer.is_a?(Hash) && answer.any? && ANSWER_KEYS.any? { |keys| answer.key?(keys.first) && (answer.keys - keys).empty? }

        raise ArgumentError, "an answer is \"text\", { text:, thinking: } or { tool:, args: }, not #{answer.inspect}"
      end

      def note_ask(messages, tools)
        @requests << Request.new(messages: messages.map { |message| sent(message) }.freeze,
                                 tools: tools.map { |tool| tool.dig(:function, :name) }.freeze)
      end

      # One wire message in the kit's own form.
      def sent(message)
        content = message[:content]
        content = content.filter_map { |part| part[:text] }.join("\n") if content.is_a?(Array)
        calls = Array(message[:tool_calls]).map do |call|
          { tool: call.dig(:function, :name), args: LLM::OpenAIChat.parse_arguments(call.dig(:function, :arguments)) }
        end
        { role: message[:role], content: content.to_s, tool_calls: calls }
      end

      def shut_down
        engine = @engine
        @engine = nil
        engine&.shutdown
      ensure
        @sandbox.leave if @own_sandbox && @sandbox
        @own_sandbox = false
      end
    end
  end
end
