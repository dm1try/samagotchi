# frozen_string_literal: true

require_relative "agent_caller"
require_relative "client_id"
require_relative "command_intake"
require_relative "delivery"
require_relative "terminal_ui/formatting"
require_relative "session"
require_relative "worker_link"
require_relative "session_command_catalog"
require_relative "parent_answers_command"
require_relative "session_inbox"
require_relative "session_manager"
require_relative "session_config"
require_relative "session_chain"
require_relative "context_quote"
require_relative "reply_wait"
require_relative "parent_report"
require_relative "turn_flow"
require_relative "guardrails/parent_approvals"
require_relative "guardrails/parent_policy"
require_relative "image_store"
require_relative "effective_model"
require_relative "host_registry"
require_relative "model_profile"
require_relative "vision_support"
require_relative "cli/command"
require_relative "cli/flags"
require_relative "cli/parent_wait"
require_relative "send_command/parent_gate"
require_relative "send_command/busy"
require_relative "session_access/local"
require_relative "session_access/exchange"

module Samagotchi
  # `chi send`: put text into sessions as the user's message, the same as
  # typing it in the attached TUI or the web composer; the other half of
  # `chi note`. Fire and forget: it returns once the message is queued, and
  # the answer shows in whatever is attached. For a script:
  #   pbpaste | chi send -m "is this the same bug?" 3fa2
  # --new starts a session instead, and --wait blocks for the reply and
  # prints it: an agent's one-shot the user can watch in the web.
  class SendCommand
    include CLI::Command
    include CLI::ParentWait

    # The cap on one turn's images the Bridge checks.
    MAX_IMAGES = ImageStore::MAX_TURN_REFS
    # A cut's outcomes in the Bridge's ack (SteerCut#cut_for_steer).
    CUT_OUTCOMES = %w[now waits off].freeze
    # How long a send to a link being continued waits for the new link to
    # be saved (InboxDelivery::Head's :continuing; the spawn is quick), and
    # how often it asks again; then it is refused.
    CONTINUING_WAIT = 10.0
    CONTINUING_POLL = 0.2

    # The pause between two looks at a continue in flight (a seam for specs).
    def self.pause(seconds) = sleep(seconds)

    USAGE = <<~TEXT
      Usage: chi send [-m TEXT] [--image PATH]... [--cut | --queue] [--as NAME] (ID|PREFIX)...
             chi send --new [--dir DIR] [--model M] [--llm-context LAYERS] [--thinking LEVEL] [--toolkit NAME] [--set KEY=VALUE]... [--parent-answers LEVEL] [--driver NAME] [-m TEXT] [--image PATH]...
             chi send --new --continues (ID|PREFIX|last:ID) [--model M] [-m TEXT] [--image PATH]...
             chi send --wait [--timeout S] [--format json] [-m TEXT] [--image PATH]... (--new | ID)
             chi send --queue --wait [--timeout S] [--format json] [-m TEXT] ID
             chi send --wait [--timeout S] [--format json] [--turn T] ID
        Sends a message to each session, as if typed in it: a turn starts, or a
        running one takes it at its next step. Yours starts a stopped session's
        worker (an agent's doesn't: see --as). A session that was continued: the
        newest link of its chain gets it (OLD → NEW (continued)), and the old
        link stays archived; one being continued now waits a moment for its new
        link. A chain's first id is a stable address for it.
        A session command (/model x, !cmd) runs as the command; --wait
        then has no reply to wait for (exit 0, status command).
        -m TEXT     the message; stdin, when piped too, goes above it as a
                    quote (context); without -m, stdin is the message
        --image PATH
                    an image sent with the message (png, jpeg, gif, webp;
                    others converted, large ones downscaled); repeat for
                    more, up to 20. Needs text too (-m or stdin) and a
                    model that sees images: a session whose model is
                    known not to is refused before anything is sent
        --new       start a new session with the message instead, as the
                    web does, and print its id
        --dir DIR   (--new) its folder, the project it belongs to; default
                    the current one (with --remote: required, that
                    machine's absolute path)
        --continues ID
                    (--new) start the next link of that session's chain:
                    in its folder, on its model (or --model's; one whose
                    host is gone falls back to the default, with a
                    warning), LLM context, thinking level, toolkit and
                    bundle settings, with a note carrying its recap and
                    last answer; it
                    is archived.
                    last:ID names the chain's latest link.
                    Without -m the new session waits idle. Refused for a
                    session continued already (naming the next link) or
                    with delegates still open
        --model M   (--new) its model; default the configured one
        --llm-context LAYERS, --llm-context-apply RULE, --llm-context-budget N
                    (--new) its own LLM context strategy (none, stale,forget),
                    apply rule and budget (64k, off), as chi takes them
        --thinking LEVEL
                    (--new) its own thinking level (off, low, medium,
                    high; default: none of its own), above a process
                    default such as SAMAGOTCHI_THINKING_LEVEL
        --toolkit NAME, --tool NAME, --no-tool NAME
                    (--new) its toolkit, the tools its prompts declare
                    (full, lean, child, a config or bundle one; default
                    config's toolkit.default), and tools declared on top
                    of it or left out (repeatable, a comma list too)
        --set KEY=VALUE
                    (--new) a setting for this session, as chi --set:
                    a core key a session may set (recap.enabled,
                    recap.sentences), typed by it, or BUNDLE.KEY over
                    config.yml's bundles: (a key its bundle's manifest
                    lists in session_settings:; numbers (3, .5) and
                    booleans (true, off, no) are typed, the rest is
                    text); repeatable: --set recap.enabled=false,
                    --set cost-cap.cap=3
        --parent-answers LEVEL
                    (--new) what a parent agent may answer on its
                    questions: hard, standard or soft, only stricter than
                    config.yml's guardrails.parent_answers (a looser one
                    warns; config.yml's applies)
        --driver NAME
                    (--new) name the agent NAME its driver (its messages go
                    in uncounted, with no header); an agent that creates
                    one drives it
        --as NAME   send as the agent NAME (agent:NAME; lowercase letters,
                    digits, - and _, up to 32), not as you. Without it, an
                    agent's marker names the sender (CLAUDECODE: claude,
                    CODEX_THREAD_ID: codex, AI_AGENT: its value; inside a
                    chi session its own, chi-ID8, and --as is ignored).
                    An agent's message restarts no stopped session, brings
                    back no archived one and runs no ! line
        --wait      wait for the answer and print it (one session); the
                    other lines go to stderr. Exit 3: it waits for an
                    answer from you: the question, its options and the
                    chi answer command go to stderr (or chi --attach ID,
                    the web). With no message (no -m, nothing piped)
                    nothing is sent: it waits for the session's next
                    reply, a running turn's too (after exit 3, 4 or 130,
                    wait again this way). To an idle session whose last
                    turn already ended, that ended turn is the answer:
                    its reply, or its end when it left none. --turn T
                    waits for that running, queued or last-ended turn
        --cut       ask the running turn to cut the generation it is
                    streaming and take the message now (a generation that
                    has streamed only thinking for steer.cut_after; else
                    the message waits for the thinking to pass it). A
                    message without --cut goes in at the running turn's
                    next step and cuts nothing. To an idle session it
                    sends normally. Refused with --wait into a running
                    turn (the steer's turn is the running one)
        --queue     run the message as a turn of its own after the running
                    turn ends, instead of merging it at its next step. To
                    an idle session it runs at once. With --wait it
                    waits for that turn's own answer, so a running turn
                    is fine. Not with --cut. Refused for a worker older
                    than queueing (it would steer; restart it)
        --timeout S (--wait) give up after S seconds, exit 4 (the turn
                    goes on); default no limit
        --turn T    (--wait, no message) wait for this turn id, from the
                    JSON's turn_id; not with -m
        --format json
                    (--wait) one JSON object on stdout, whatever the end:
                    status answered (text), question (question,
                    answer_with), turn_id when known, running, or failed, canceled,
                    limit, no_answer, error, worker_gone, stopped,
                    command, waiting_for_owner (detail); with --cut or --queue also
                    delivery (what the worker applied: next_step, cut,
                    queue), with --cut also cut (now, waits, off)
        Exit with --wait: 0 answered, 1 failed or gone, 2 usage, 3 a
        question waits (or the owner, for a participant's token), 4
        still running (--timeout), 130 Ctrl-C.
        Sessions on this machine, or another's: chi --remote NAME send …
        (chi remote). Answers show in the attached TUI or web page, not
        here.
        Find ids with: chi sessions list --live [--scope=all] [--format tsv]
    TEXT

    FLAGS = CLI::Flags.new(help: CLI::Command::HELP_WORDS) do |f|
      f.value "-m", "--message"
      f.switch "--new"
      f.value "--dir"
      f.value "--continues"
      f.value "--model"
      f.value "--llm-context", key: :llm_strategy
      f.value "--llm-context-apply", key: :llm_apply
      f.value "--llm-context-budget", key: :llm_budget
      f.value "--thinking"
      f.value "--toolkit"
      f.value "--tool", key: :tools, repeat: true
      f.value "--no-tool", key: :no_tools, repeat: true
      f.value "--set", key: :sets, repeat: true
      f.value "--parent-answers", key: :parent_answers
      f.value "--image", key: :images, repeat: true
      f.switch "--wait"
      f.switch "--cut"
      f.switch "--queue"
      f.value "--timeout"
      f.value "--format"
      f.value "--turn"
      f.value "--as", key: :as
      f.value "--driver", key: :driver
      # Starting a turn in every live session at once is too easy to do
      # by accident.
      f.refuse "--all", "there is no --all: name the sessions"
    end

    # Whether +model_name+ (a session's; blank: the configured default)
    # takes images, decided as its worker decides before a turn with images
    # (Engine#turn_vision: VisionSupport, with models.<name>.vision under
    # the name as given (maybe an alias), the alias's target, the part
    # after a host prefix and the bare name). A native
    # host whose /props doesn't answer is unknown here, not a no: the
    # worker asks again when the turn runs.
    # @param typed [String, nil] the name the model was typed as (a session's model_typed)
    # @return [VisionSupport::Answer] value nil when unknown
    def self.vision_answer(model_name, registry: nil, typed: nil)
      registry ||= HostRegistry.current
      name = ModelProfile.required_model_name(model_name)
      model = EffectiveModel.of(registry, ModelChoice.new(name: name, typed: typed.to_s.strip.empty? ? name : typed))
      return model.vision_support(nil) if model.chat?

      answer = model.vision_support(model.profile_resolution.profile)
      props = model.client.server_props(model: model.bare)
      return UNKNOWN_VISION if answer.no? && !props&.answered? && !configured_no?(answer)

      answer
    rescue StandardError
      UNKNOWN_VISION
    end

    UNKNOWN_VISION = VisionSupport::Answer.new(value: nil, reason: nil)

    # .vision_refusal for +model_name+ (+typed+: as the user typed it) on
    # .vision_answer's answer: chi web's turn and create routes and a
    # participant's turn ask this one helper.
    def self.vision_refusal_for(model_name, typed: nil) = vision_refusal(model_name, vision_answer(model_name, typed: typed))

    # What to say when +answer+ (.vision_answer's for +model_name+) is a
    # no, or nil: the words chi send and chi web's turn and create routes
    # refuse images with.
    def self.vision_refusal(model_name, answer)
      return nil unless answer.no?

      name = model_name.to_s.strip
      name = Samagotchi::Config.get("default.model").to_s.strip if name.empty?
      name = "the model" if name.empty?
      "#{name} can't take images (#{answer.reason}); send text only or switch the model (/model)"
    end

    # The model a --continues link of +previous+ runs, for the images
    # check: +model+'s (blank: the previous link's, else the default it
    # falls back to; SessionContinue.model_for).
    # @return [Array(String, String)] [model_name, model_typed]
    # @raise [ModelProfile::MissingModel] a model it can't start on
    def self.continued_model(previous, model)
      choice = SessionContinue.model_for(previous, model)
      inherited = model.to_s.strip.empty? && choice.warning.nil?
      inherited ? [previous.model_name, previous.model_typed] : [choice.model, nil]
    end

    # A no from the config (models: / hosts: vision: false) holds without
    # the server.
    def self.configured_no?(answer) = answer.reason.to_s.include?("sets vision: false")
    private_class_method :configured_no?

    # @param argv [Array<String>] the arguments after "send"
    # @param access [SessionAccess::Local, nil] where the sessions are;
    #   default this machine's, in +state_dir+
    # @param env [Hash] where the agent markers are read (ENV; specs pass their own)
    def initialize(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr, state_dir: nil, access: nil, env: ENV)
      @argv = argv.dup
      @env = env
      @stdin = stdin
      @stdout = stdout
      @stderr = stderr
      @state_dir = state_dir || Session.default_state_dir
      @access = access || SessionAccess::Local.new(state_dir: @state_dir)
    end

    private

    # Under #run (CLI::ParentWait).
    # @return [Integer] exit status: 0 all sent, 1 any refused or failed,
    #   2 usage; with --wait 0 answered, 3 waiting for an answer, 4 still
    #   running after --timeout, 130 Ctrl-C (the turn goes on)
    def run_parsed(options)
      # With --wait stdout is the answer alone.
      @info = options[:wait] ? @stderr : @stdout
      @waiting = options[:wait] == true
      @cut = options[:cut] == true
      @queue = options[:queue] == true
      return CLI::Exit::USAGE unless (@agent = agent_name(options))

      @agent = nil if @agent == :owner
      prompt = compose(utf8(read_stdin), utf8(options[:message]))
      # Before the wait-only case, which would drop the images.
      return usage_error("--image needs a message: pass -m TEXT or pipe it in") if prompt.nil? && !options[:images].empty?
      return usage_error("--turn cannot be used with a message") if options[:turn] && prompt
      return run_wait_only(options) if prompt.nil? && options[:wait] && !options[:new]

      # The next link of a chain may start idle, waiting for its first message.
      idle_link = prompt.nil? && options[:continues]
      return usage_error("--wait needs a message to wait for: pass -m TEXT") if idle_link && options[:wait]
      return usage_error("no message: pass -m TEXT or pipe it in") unless prompt || idle_link

      begin
        prompt &&= SessionInbox.checked_text(prompt, noun: "message")
      rescue SessionInbox::NoteRejected => e
        @stderr.puts("chi send: #{e.message}")
        return 1
      end
      # A UI-only command (/stats, /exit, …) runs in the terminal and the web,
      # not in the worker: sent through, the line reaches the model as a
      # prompt. Refused before anything is sent (no --new session either), as
      # is a private command core knows (/share: CommandIntake.message_refusal).
      if prompt && (local = local_command(prompt))
        return refuse_local_command(local, options)
      end

      # A parent agent's /continue yes held to guardrails.parent_answers,
      # and a /parent-answers that loosens: refused before anything is sent.
      # Machine-local (the targets' session files, this machine's
      # config.yml): remotely the server's (its /turn and create routes
      # check the line chi send's client_id marks; the worker checks a
      # CLI_ANSWER /continue again).
      unless @access.remote?
        gate = ParentGate.new(options, state_dir: @state_dir, ids: (resolved_ids(options) unless options[:new]))
        if prompt && (refusal = gate.continue_refusal(prompt))
          @stderr.puts("chi send: #{refusal}")
          return CLI::Exit::FAILED
        end
        if prompt && gate.loosens?(prompt)
          error_line("chi send: refused: #{ParentAnswersCommand::REFUSED}")
          return CLI::Exit::FAILED
        end
      end
      # A file that is not there or not an image: a run-time failure (1),
      # reported in the --format json line too; --image itself was fine.
      # Client-side on any backend: the files are this machine's.
      return CLI::Exit::FAILED unless ingest_images(options[:images])

      return run_new(prompt, options) if options[:new]
      return run_wait(prompt, options) if options[:wait]

      # One id at a time, so each line follows the order of the ids given;
      # two that reach the same link (an old id and its newest link) send
      # once, also when an old id's send followed a continue (#deliver) to
      # a link named after it: seen is where each one went.
      seen = {}
      results = targets(options).map do |target|
        next unsent(target) unless target.is_a?(InboxDelivery::Resolved)
        next true if seen[target.id]

        seen[target.id] = true
        @sent_to = nil
        sent = deliver(target, prompt)
        seen[@sent_to.id] = true if sent && @sent_to
        sent
      end
      results.all? ? 0 : 1
    ensure
      FileUtils.rm_rf(@image_dir) if @image_dir
    end

    def command_name = "chi send"

    # @return [Hash, Integer] the options, or the exit status after the
    #   help or a usage error
    def parse
      parsed = parse_flags(FLAGS, @argv, images: [])
      return parsed if parsed.is_a?(Integer)

      options = parsed.options.merge(ids: parsed.args)
      return usage_error("--cut and --queue: choose one") if options[:cut] && options[:queue]

      if options[:format]
        return usage_error("--format needs --wait") unless options[:wait]
        return usage_error("--format takes text or json") unless FORMATS.include?(options[:format])
      end
      if options[:timeout]
        return usage_error("--timeout needs --wait") unless options[:wait]

        options[:timeout] = Float(options[:timeout], exception: false)
        return usage_error("--timeout takes seconds") unless options[:timeout]&.positive?
      end
      return usage_error("--turn needs --wait") if options[:turn] && !options[:wait]
      return usage_error("--turn is only for waiting without a message") if options[:turn] && (options[:new] || options[:queue] || options[:cut])
      return usage_error("--wait takes one session") if options[:wait] && options[:ids].uniq.size > 1
      return usage_error("at most #{MAX_IMAGES} images") if options[:images].size > MAX_IMAGES
      return new_options(options) if options[:new]

      %i[dir model continues thinking toolkit driver].each { |key| return usage_error("--#{key} needs --new") if options[key] }
      TOOLKIT_FLAGS.each { |key, flag| return usage_error("#{flag} needs --new") unless Array(options[key]).empty? }
      LLM_CONTEXT_FLAGS.each { |key, flag| return usage_error("#{flag} needs --new") if options[key] }
      return usage_error("--set needs --new") unless Array(options[:sets]).empty?
      return usage_error("--parent-answers needs --new") if options[:parent_answers]
      return usage_error("give session ids") if options[:ids].empty?

      options
    end

    # The --llm-context* option keys, and their fields.
    LLM_CONTEXT_FLAGS = { llm_strategy: "--llm-context", llm_apply: "--llm-context-apply",
                          llm_budget: "--llm-context-budget" }.freeze
    LLM_CONTEXT_FIELDS = { llm_strategy: :strategy, llm_apply: :apply, llm_budget: :budget_tokens }.freeze
    # --tool / --no-tool's option keys.
    TOOLKIT_FLAGS = { tools: "--tool", no_tools: "--no-tool" }.freeze

    def new_options(options)
      return usage_error("--new takes no session ids: it starts one session") unless options[:ids].empty?
      return usage_error("--driver takes an agent's name: lowercase letters, digits, - and _") if options[:driver] && !AgentCaller.clean(options[:driver])
      return usage_error("--continues keeps the previous session's driver; leave out --driver") if options[:driver] && options[:continues]

      if options[:continues]
        taken = [("--dir" if options[:dir])] +
                LLM_CONTEXT_FLAGS.filter_map { |key, flag| flag if options[key] } + [("--thinking" if options[:thinking])] +
                [("--toolkit" if options[:toolkit])] + TOOLKIT_FLAGS.filter_map { |key, flag| flag unless Array(options[key]).empty? } +
                [("--set" unless Array(options[:sets]).empty?), ("--parent-answers" if options[:parent_answers])]
        unless taken.compact.empty?
          return usage_error("--continues takes the previous session's folder, LLM context, thinking level, " \
                             "toolkit, bundle settings and parent_answers; " \
                             "leave out #{taken.compact.join(", ")}")
        end
      end

      words = LLM_CONTEXT_FIELDS.filter_map { |key, field| [field, options[key]] if options[key] }.to_h
      begin
        options[:llm_context] = LLMContextOverride.update(nil, words) unless words.empty?
      rescue ArgumentError => e
        return usage_error(e.message)
      end

      if options[:thinking]
        word = options[:thinking].strip.downcase
        unless Thinking::LEVELS.map(&:to_s).include?(word)
          return usage_error("--thinking takes #{Thinking::LEVELS.join(", ")}, not #{options[:thinking]}")
        end

        options[:thinking] = Thinking.session_level(word)
      end
      if options[:parent_answers]
        level = Guardrails::ParentPolicy.parse_level(options[:parent_answers])
        unless Guardrails::ParentPolicy::ORDER.include?(level)
          return usage_error("--parent-answers takes #{Guardrails::ParentPolicy::ORDER.join(", ")}, not #{options[:parent_answers]}")
        end

        options[:parent_answers] = level
      end
      return remote_new_options(options, words) if @access.remote?

      toolkit = Toolkit.from_flags(name: options[:toolkit], add: options[:tools], remove: options[:no_tools])
      options[:toolkit_value] = toolkit if toolkit
      begin
        options[:settings] = SessionConfig.from_flags(options[:sets]) unless Array(options[:sets]).empty?
      rescue SessionConfig::Error => e
        return usage_error(e.message)
      end

      if options[:dir]
        options[:dir] = File.expand_path(options[:dir])
        return usage_error("no folder #{options[:dir]}") unless File.directory?(options[:dir])
      end
      options
    end

    # --new against a remote: its folder is given, as that machine's
    # absolute path (D4: none is guessed from this one's), and the setup
    # flags go as typed (SetupWords): the toolkit's default, the bundles a
    # --set names and the folder are the remote's to check.
    def remote_new_options(options, llm_words)
      unless options[:continues]
        # One line: the fix is in it, the whole usage would bury it.
        return usage_error("--new on #{remote_name} needs --dir: a folder there", usage: nil) unless options[:dir]
        unless options[:dir].start_with?("/")
          return usage_error("--dir is a folder on #{remote_name}: give its absolute path", usage: nil)
        end
      end

      settings = Array(options[:sets]).to_h do |pair|
        key, sep, value = pair.partition("=")
        return usage_error("--set takes KEY=VALUE, not #{pair}") if sep.empty? || key.strip.empty?

        [key.strip, value]
      end
      options[:setup_words] = SessionAccess::SetupWords.new(
        llm_context: (llm_words unless llm_words.empty?), thinking: options[:thinking]&.to_s,
        toolkit: options[:toolkit], tools: Array(options[:tools]), no_tools: Array(options[:no_tools]),
        settings: (settings unless settings.empty?), parent_answers: options[:parent_answers]
      )
      options
    end

    def remote_name = @access.respond_to?(:name) ? @access.name : "the remote"

    # With both, stdin is the context quoted above the message; with one,
    # it goes in as is. nil when both are blank.
    def compose(context, message)
      context = nil if context.to_s.strip.empty?
      message = nil if message.to_s.strip.empty?
      return message || context unless context && message

      "#{ContextQuote.block(context)}#{message}"
    end

    # A worker session like the web start page's: saved as running with the
    # message before its worker spawns, so lists and the web show it at
    # once. The full id, so a script can pass it on. The model's host is
    # checked here (in spawn_session, as in the web): an unknown one is
    # refused before anything is spawned; an id the host's saved model list
    # doesn't have starts with a warning on stderr.
    # @return [Integer] the exit status
    def run_new(prompt, options)
      images = !@images.empty?
      model, typed = continued_model(options)
      return 1 if model == false

      # Machine-local (this machine's model registry): remotely the
      # server's (P2: the create route checks vision).
      if images && (refusal = vision_refusal(model, typed: typed))
        error_line("chi send: refused: #{refusal}")
        return 1
      end
      # With images the web's way: idle (the message names it in the
      # lists), the images copied in, then the message as a turn. So too a
      # line that may be a session command (/model x): its worker's answer
      # says whether it ran as one.
      through_worker = images || command_like?(prompt)
      begin
        session = @access.create(new_session_spec(prompt, options, through_worker: through_worker))
      rescue SessionAccess::BadRequest => e
        return usage_error(e.message)
      rescue SessionContinue::Refused, SessionManager::ArchiveRefused, SessionManager::OwnedByTUI,
             SessionAccess::Refused => e
        error_line("chi send: refused: #{e.message}")
        return 1
      rescue StandardError => e
        error_line("chi send: could not start a session: #{e.message}")
        return 1
      end
      error_line("chi send: warning: #{session.model_warning}") if session.model_warning
      # Remotely the server's config.yml caps it (its create's warning).
      capped = if @access.remote?
                 session.parent_answers_warning
               else
                 Guardrails::ParentPolicy.capped_note(options[:parent_answers])
               end
      error_line("chi send: warning: --parent-answers #{capped}") if capped
      if through_worker
        return 1 unless deliver_new(session, prompt)
      else
        @info.puts("#{session.id}  started#{continued_words(session)}")
      end
      @session_id = session.id
      return 0 unless options[:wait]
      return report_command(session.id) if @sent_command

      start = @access.prepare_wait(session.id, session: session, created: true)
      target = ReplyWait::Target.first_message(start, @delivered, direct_turn: session.first_turn_id)
      wait_for_reply(session.id, target: target, timeout: options[:timeout])
    end

    # What chi send --new asks to create: through the worker (images, a
    # session command), it starts idle with the message as its preview.
    # Without --dir its folder is the current one (spawn_session's
    # default): machine-local, so remotely --dir is required (D4).
    # @return [SessionAccess::NewSession]
    def new_session_spec(prompt, options, through_worker:)
      start = through_worker ? { prompt: nil, preview: prompt } : { prompt: prompt }
      # For a remote's create route, which checks them as this machine does
      # before it creates (the first line's client_id, the images' model).
      start = start.merge(client_id: client_id_for(prompt), images: !@images.empty?)
      if options[:continues]
        return SessionAccess::NewSession.new(**start, continues: options[:continues], model_name: options[:model])
      end

      # chi send takes no --memory, --mute or --append-system-prompt (a
      # sender's flags, not a terminal's).
      setup = options[:setup_words] || SessionSetup.from_request(llm_context: options[:llm_context], thinking: options[:thinking],
                                                                 toolkit: options[:toolkit_value], settings: options[:settings],
                                                                 parent_answers: options[:parent_answers])
      # --driver: the agent the owner names as its driver (Session#driver).
      start[:driver] = ClientId.agent(AgentCaller.clean(options[:driver])) if options[:driver]
      SessionAccess::NewSession.new(**start, working_directory: options[:dir], model_name: options[:model], setup: setup)
    end

    # The model the new session will run, for the images check: --model
    # (nil: the default), or with --continues the one the new link will run
    # (SessionContinue.model_for: --model's, else the previous link's, else
    # the default it falls back to). Machine-local (the previous link's
    # file, this machine's models): remotely the server's, with the vision
    # check (P2).
    # @return [Array, false] [model_name, model_typed], or false after the
    #   error line (no such session, a model it can't start on)
    def continued_model(options)
      # Remotely the server reads the previous link (its vision check).
      return [options[:model], nil] unless options[:continues] && !@access.remote?

      previous = Session.load(SessionChain.resolve(options[:continues], state_dir: @state_dir), state_dir: @state_dir)
      self.class.continued_model(previous, options[:model])
    rescue ModelProfile::MissingModel => e
      error_line("chi send: could not start a session: #{e.message}")
      false
    rescue ArgumentError => e
      error_line("chi send: #{e.message}")
      false
    end

    def continued_words(session)
      return "" unless session.continues

      moved = Array(session.moved_children).size
      context = session.moved_context&.words
      " (continues #{session.continues[0, 8]}#{"; #{moved} delegate#{"s" if moved != 1} moved" if moved.positive?}" \
        "#{"; #{context}" if context})"
    end

    # One existing session, then its next reply. The cursor and baseline
    # are taken before the message goes in, so neither an older reply nor a
    # turn that ends before the first look is mistaken for the answer. A
    # running turn is refused: a message that misses it runs next, and the
    # running one's reply would come back as the answer. Not with --queue:
    # the message's own turn is waited for (ReplyWait's turn:, its
    # enqueued_id), whatever runs before it.
    # @return [Integer] the exit status
    def run_wait(prompt, options)
      target = wait_target(options) or return 1
      return run_participant_wait(target, prompt, options) if @access.participant?

      # Local: one read for the check and the baseline; remotely the
      # server's wait prepare route reads both (Busy's words). Again for a
      # link a continue moved the send to (#deliver).
      start = nil
      sent = deliver(target, prompt) do |at|
        session = @access.show(at.id) unless @access.remote?
        if (busy = @access.busy(at.id, queue: @queue, session: session))
          @wait_target = at
          @session_id = at.id
          error_line("#{at.label}  #{busy.message(via: @access.invocation)}")
          next false
        end

        start = @access.prepare_wait(at.id, session: session)
        true
      end
      return 1 unless sent

      @wait_target = target = @sent_to
      @session_id = id = target.id
      return report_command(id, label: target.label) if @sent_command

      target = ReplyWait::Target.message(start, @delivered, queue: @queue)
      wait_for_reply(id, target: target, timeout: options[:timeout])
    end

    # A participant's --wait -m (a participant turn through chi --remote
    # with their token): their message always runs as a queued turn of its
    # own, so a running turn doesn't refuse it and
    # there is no busy check (the owner's route, refused to them). Their
    # wait routes take only a turn of theirs: the wait is on the one just
    # queued, as --wait --turn T.
    # @return [Integer] the exit status
    def run_participant_wait(target, prompt, options)
      id = target.id
      return 1 unless deliver(target, prompt)

      turn = @delivered.enqueued_id.to_s
      if turn.empty?
        error_line("chi send: #{target.label}: the turn's id didn't come back; chi --remote … send --wait --turn T waits once you have it")
        return 1
      end
      start = @access.prepare_wait(id, turn: turn)
      target = ReplyWait::Target.participant(start, turn: turn)
      wait_for_reply(id, target: target, timeout: options[:timeout])
    end

    # --wait with no message: the session's next reply, sending nothing,
    # so an agent can go back to waiting after exit 3 or 130. A running
    # turn is fine here (nothing joins its queue); a question pending now
    # was already reported. An idle session with no worker
    # waits for whatever wakes one (the web, chi send) rather than calling
    # it gone. The turn running now, or the one whose continue offer
    # stands, is the one waited for (ReplyWait.own_turn): its reply, not a
    # turn's queued behind it; with none known, the next reply. An idle
    # session whose last turn already ended (no question standing) went
    # idle in the gap between waits: that turn's end is the answer — its
    # reply, or its no-reply outcome — so the wait returns it at once
    # (ReplyWait's ended_before:) instead of timing out "running" again.
    # A continued session's wait is on its newest link, but --turn T of the
    # old link (from before the continue) waits on the old one.
    # @return [Integer] the exit status
    def run_wait_only(options)
      target = wait_target(options) or return 1
      requested_turn = options[:turn]&.to_s
      id = target.id
      if requested_turn && target.asked != id && @access.prepare_wait(target.asked, turn: requested_turn).known_turn
        @wait_target = target = InboxDelivery::Resolved.new(id: target.asked, asked: target.asked, via: :same)
        @session_id = id = target.id
      end
      start = @access.prepare_wait(id, turn: requested_turn)
      if requested_turn && !start.known_turn
        error_line("chi send: turn #{requested_turn} is not a running, queued, or last ended turn")
        return 1
      end
      target = ReplyWait::Target.wait_only(start, requested: requested_turn)
      wait_for_reply(id, target: target, timeout: options[:timeout])
    end

    # A new idle session's first turn, with the images. Its worker's Bridge
    # first: deliver_turn wakes a worker when none owns the session yet,
    # and the spawned one takes its lock only once it runs.
    # @return [Boolean] whether the message was queued
    def deliver_new(session, prompt)
      result = nil
      begin
        refs = upload_images(session.id)
        if @access.await_worker(session.id, timeout: SessionManager::TURN_BRIDGE_WAIT)
          result = @access.deliver_turn(session.id, prompt: prompt, client_id: client_id_for(prompt), images: refs)
        end
      rescue SessionAccess::Refused => e
        @info.puts("#{session.id}  refused: #{e.message}")
        return false
      rescue StandardError => e
        @info.puts("#{session.id}  failed: #{e.message}")
        return false
      end
      # Kept, not deleted: it holds the images, and the message shows as
      # its preview; the user can attach and send it again.
      unless result
        attach = @access.invocation.attach(session.id)
        @info.puts("#{session.id}  failed: #{WorkerLink.did_not_start}; the session is kept (#{attach})")
        return false
      end
      unless result.accepted?
        @info.puts("#{session.id}  #{result.refusal_text}")
        return false
      end

      @delivered = result
      @sent_command = result.command?
      @info.puts("#{session.id}  started#{continued_words(session)}#{with_images}#{"; #{SENT_COMMAND}" if @sent_command}")
      true
    end

    SENT_COMMAND = "sent as a session command"

    # chi send's client id (an agent's, agent:<name>, when one sends:
    # #agent_name), or chi answer's for a parent agent's /continue yes (the
    # worker holds that to its guardrails.parent_answers): an agent's
    # always is one, a marker-less process's when ParentGate says so.
    def client_id_for(prompt)
      continue = @agent ? TurnFlow.continue_yes?(prompt) : ParentGate.parent_continue?(prompt, env: @env)
      continue ? ClientId::CLI_ANSWER : AgentCaller.send_id(name: @agent)
    end

    # Who sends (AgentCaller.send_name): the agent's name, :owner for none,
    # or nil after a usage error (an --as that is not a name).
    def agent_name(options)
      name, error, note = AgentCaller.send_name(as: options[:as], env: @env)
      return usage_error(error) && nil if error

      @stderr.puts("chi send: #{note}") if note
      name || :owner
    end

    # Whether +text+ may be a session command, which only its worker knows
    # (a bundle's too).
    def command_like?(text) = text.to_s.lstrip.start_with?("/", "!")

    # @return [Commands::Registry::Entry, nil] SessionCommandCatalog.ui_only_entry
    def local_command(text) = SessionCommandCatalog.ui_only_entry(text) || (SessionCommandCatalog.builtin_registry.lookup(text) if CommandIntake.message_refusal(text))

    # A UI-only command: nothing is sent (with --new, no session is created
    # either). /stats points at its model-free reader and names the session;
    # the others just say the worker doesn't run them. Exit 1, as other
    # refusals; with --wait --format json the line is the usual error object
    # (ParentWait's end-of-run line when the reply never comes).
    # @return [Integer] 1
    def refuse_local_command(entry, options)
      if options[:new]
        error_line("chi send: refused: #{local_refusal(entry.name, nil)}")
      elsif options[:wait]
        # --wait: the JSON line goes to stdout, @info is stderr; an unknown
        # or ambiguous id gets resolve's own error line.
        target = wait_target(options) or return CLI::Exit::FAILED
        @stderr.puts("#{target.label}  refused: #{local_refusal(entry.name, target.id)}")
      else
        targets(options).each do |target|
          next unsent(target) unless target.is_a?(InboxDelivery::Resolved)

          @info.puts("#{target.label}  refused: #{local_refusal(entry.name, target.id)}")
        end
      end
      CLI::Exit::FAILED
    end

    def local_refusal(name, id) = CommandIntake.message_refusal(name) || SessionCommandCatalog.ui_only_refusal(name, id, runner: "chi send", remote: @access.invocation.remote)

    # --wait after a message that ran as a session command: no reply comes
    # for it. Its output shows where the session is open.
    # @param label [String] how the line names it (a chain's label, #target)
    # @return [Integer] 0
    def report_command(id, label: id[0, 8])
      detail = "#{SENT_COMMAND}: no reply to wait for (its output shows in #{@access.invocation.open_it(id)})"
      if @json
        @stdout.puts(JSON.generate({ status: "command", session_id: id, **asked_extra, detail: detail }))
        @stdout.flush
        @reported = true
      else
        @stderr.puts("#{label}  #{detail}")
      end
      CLI::Exit::OK
    end

    # A followed send (a head #target resolved) is refused when a continue
    # took its link since (DeliverResult#continued?): it resolves again
    # (#follow_again) and goes to the new link, until CONTINUING_WAIT after
    # the first refusal; never to the old link. A busy one goes again, the same link too.
    # @param target [InboxDelivery::Resolved] the session (#target)
    # @yieldparam at [InboxDelivery::Resolved] each link about to be sent to
    # @yieldreturn [Boolean] false: nothing is sent (its line printed)
    # @return [Boolean] whether the message was queued (@sent_to: where)
    def deliver(target, prompt, deadline: nil, &before)
      return false if block_given? && !yield(target)

      id = target.id
      short = target.label
      # --cut asks the running turn for a cut (to an idle session an
      # ordinary message: nothing to cut). --queue always goes as a queue,
      # idle or not: the Bridge acks next_step to an idle worker and the
      # file still carries it, so a turn another client starts first never
      # merges it, and its turn and reply carry its enqueued_id (the
      # --wait's turn:); a worker older than queueing is refused.
      # The vision check is machine-local (this machine's model registry):
      # remotely the server's (P2), as for --new.
      pass = exchange.attempt(target, prompt, client_id: client_id_for(prompt), queue: @queue, cut: @cut,
                                              images: ImageUpload.new(method(:upload_images)), check: method(:image_check))
      if pass.is_a?(SessionAccess::Exchange::Stopped)
        @info.puts("#{short}  refused: #{pass.refusal}")
        return false
      end
      owner = pass.owner
      running = pass.running
      refs = pass.refs
      delivery = pass.delivery
      result = pass.result
      if result.continued? || result.busy?
        # Copied in before the refusal: not the old link's to keep.
        @access.discard_images(id, refs)
        deadline ||= monotonic + self.class::CONTINUING_WAIT
        again = follow_again(target, deadline, busy: result.busy?)
        return unsent(again) if again.is_a?(Unsent)
        return deliver(again, prompt, deadline: deadline, &before) if again
      end
      unless result.accepted?
        @info.puts("#{short}  #{result.refusal_text}#{"; ask your user to start it: #{@access.invocation.start_stopped(id)}" if result.stopped?}")
        return false
      end

      @sent_to = target
      @sent_command = result.command?
      if @sent_command
        @info.puts("#{short}  #{SENT_COMMAND}")
        return true
      end

      @delivered = result
      # What the worker applied, for --format json: its ack's delivery
      # (next_step for an idle session) and a cut's outcome.
      @sent_delivery = result.delivery || delivery
      @sent_cut = result.cut
      note = if @access.participant? then participant_note(id, result)
             else delivery_note(id, result, delivery: delivery, running: running, owner: owner)
             end
      @info.puts("#{short}  sent#{with_images}#{note}")
      true
    rescue SessionManager::ScratchSession => e
      @info.puts("#{short}  refused: #{e.message}")
      false
    rescue SessionManager::OwnedByTUI
      @info.puts("#{short}  refused: it is #{OwnerLock::TUI_BUSY}; send once it ends")
      false
    rescue StandardError => e
      @info.puts("#{short}  failed: #{e.message}")
      false
    end

    # What the line says became of the message: a plain one goes in at the
    # running turn's next step (nothing cuts by default); a --cut one names
    # the outcome from the ack (now, waits, off); a --queue one runs after
    # the turn (or now, when the turn ended before it went in); images keep
    # their own wording; an idle session's turn simply runs. A link reached
    # after waiting on its continue (#target) has the continue's own spawn
    # starting its worker: no worker yet doesn't mean this send started it.
    # @param result [SessionManager::DeliverResult] the accepted delivery
    #   (its ack is {} for the input file)
    # @return [String] "" or " (...)"
    def delivery_note(id, result, delivery:, running:, owner:)
      return " (started its worker)" if owner.nil? && !@continued_here&.key?(id)
      return queue_note(result, running: running) if Delivery.queue?(delivery)
      return "" unless running
      # A participant's turn was running: the worker queued it.
      return queue_note(result, running: running) if result.delivery == Delivery::QUEUE

      # A busy worker runs a message with images as its own next turn
      # rather than merging it into the running one.
      return " (runs after the current turn)" unless @images.empty?

      # The TUIs' words for a cut's outcome. No outcome: a plain message,
      # or the input file (the Bridge went away), which the next step's
      # drain takes.
      outcome = Delivery.cut?(delivery) ? result.cut.to_s : ""
      return " (goes in at the running turn's next step)" unless CUT_OUTCOMES.include?(outcome)

      " #{TerminalUI::Formatting.steer_cut_note(outcome.to_sym, result.cut_after)}"
    end

    # A participant's message: queued as a turn of its own, its id the one
    # their wait takes.
    def participant_note(id, result)
      turn = result.enqueued_id.to_s
      return " (queued as their own turn)" if turn.empty?
      return " (queued as turn #{turn})" if @waiting

      " (queued as turn #{turn}; #{@access.invocation.command("send --wait --turn #{turn} #{id}")} waits for its reply)"
    end

    # A --queue, worded from the Bridge's ack: queue when a turn ran as it
    # went in (one another client started too), next_step when none did
    # (it runs now). The input file (no Bridge) carries the queue to
    # whichever turn runs: worded from the session as chi read it.
    def queue_note(result, running:)
      queued = result.delivery.nil? ? running : result.delivery == Delivery::QUEUE
      return " (queued: runs after the current turn)" if queued

      running ? " (the running turn had ended: it runs now)" : " (nothing running: it runs now)"
    end

    # More keys for --format json, with --cut or --queue only (the line is
    # unchanged otherwise): the delivery the worker applied (next_step to
    # an idle session) and a cut's outcome (now, waits, off). --cut --wait
    # is refused for a running turn, so its json line says next_step.
    # A continued session's names the id asked too (asked_extra).
    def report_extra
      return asked_extra unless @cut || @queue

      extra = asked_extra.merge(delivery: @sent_delivery || Delivery::NEXT_STEP)
      extra[:cut] = @sent_cut if @sent_cut
      extra
    end

    # The sessions the ids name, each once and in the order given, resolved
    # once up front (#target): what ParentGate checks, what the message
    # goes to, what --wait waits on.
    # @return [Array<InboxDelivery::Resolved, Unsent>]
    def targets(options)
      @targets ||= options[:ids].uniq.map { |given| target(given) }
    end

    # The targets' ids, for ParentGate (one that names none is skipped:
    # its line comes where it is sent).
    def resolved_ids(options) = targets(options).grep(InboxDelivery::Resolved).map(&:id)

    # --wait's one target, kept for the JSON lines (@session_id: its id;
    # asked_extra); nil after its line (an Unsent is kept too: a continue
    # in flight's refusal names the id asked).
    # @return [InboxDelivery::Resolved, nil]
    def wait_target(options)
      target = targets(options).first
      @wait_target = target
      unless target.is_a?(InboxDelivery::Resolved)
        unsent(target)
        return nil
      end

      @session_id = target.id
      @wait_target = target
    end

    # The --format json line's asked, whatever the end once the id given
    # resolved (an answer, a refusal, an error): that id, when it is not
    # the line's session_id (the wait is on a later link of its chain, or a
    # continue in flight refused it before there was one); {} otherwise.
    def asked_extra
      asked = @wait_target&.asked
      asked && asked != @session_id ? { asked: asked } : {}
    end

    # ParentWait's error line: asked too (asked_extra).
    def error_extra = asked_extra

    # An id given that names no session to send to, and the line that says
    # why: an error line (no such session, a prefix of several) or a
    # refusal on the info stream (a continue in flight: +asked+ the full id
    # given, nil for the others).
    Unsent = Data.define(:line, :error, :asked) do
      def initialize(line:, error:, asked: nil) = super
    end

    # +given+'s session (an id or a prefix), then where input for it goes
    # (SessionAccess#head): a continued session's chain's newest link. A
    # continue of it in flight (:continuing: the new link not saved yet)
    # is asked again for up to CONTINUING_WAIT, then refused; the old link
    # is never sent to (a send would un-archive it beside the new one).
    # @return [InboxDelivery::Resolved, Unsent]
    def target(given)
      found = exchange.locate(given)
      return unsent_of(found) if found.is_a?(SessionAccess::Exchange::Unsent)

      (@continued_here ||= {})[found.target.id] = true if found.waited
      found.target
    end

    # An Exchange::Unsent as the line chi send prints: a continue in
    # flight's refusal (info), or the resolve's error (+error+ true).
    def unsent_of(found)
      if found.reason == :continuing
        Unsent.new(line: "#{found.asked[0, 8]}  refused: #{found.message}", error: false, asked: found.asked)
      else
        Unsent.new(line: "#{command_name}: #{found.message}", error: true)
      end
    end

    # +refused+'s id resolved again after a continue took its link
    # (#deliver): Exchange#relocate, until +deadline+. The new link's
    # worker is the continue's spawn to start (#delivery_note).
    # @return [InboxDelivery::Resolved, Unsent, nil] nil: out of time
    def follow_again(refused, deadline, busy: false)
      again = exchange.relocate(refused, deadline, busy: busy) { |look| (@continued_here ||= {})[look.target.id] = true }
      return nil unless again
      return unsent_of(again) if again.is_a?(SessionAccess::Exchange::Unsent)

      (@continued_here ||= {})[again.target.id] = true unless busy && again.target.id == refused.id
      again.target
    end

    # The send's Exchange: the class's pause and continue wait, read when
    # it is built (the specs stub both).
    def exchange
      @exchange ||= SessionAccess::Exchange.new(@access, pause: ->(seconds) { self.class.pause(seconds) },
                                                         continuing_wait: self.class::CONTINUING_WAIT,
                                                         continuing_poll: self.class::CONTINUING_POLL)
    end

    # Exchange#attempt's images: this send's, copied into each target.
    ImageUpload = Data.define(:uploader) do
      def upload(id) = uploader.call(id)
    end

    # Exchange#attempt's check: images to a model known not to take them.
    def image_check(session)
      vision_refusal(session.model_name, typed: session.model_typed) unless @images.empty?
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    # Prints +unsent+'s line. @return [false]
    def unsent(unsent)
      unsent.error ? error_line(unsent.line) : @info.puts(unsent.line)
      false
    end

    # What to say when +model_name+ is known not to take images, or nil
    # (it does, or it is unknown: sent as before). Asked once per model.
    def vision_refusal(model_name, typed: nil)
      # Remotely the server's (check_vision on its turn and create routes).
      return nil if @access.remote?

      @vision ||= {}
      answer = @vision[[model_name.to_s, typed.to_s]] ||= self.class.vision_answer(model_name, typed: typed)
      self.class.vision_refusal(model_name, answer)
    end

    # Each --image read, converted and downscaled once, into a scratch
    # session dir; each target then gets copies of the stored files. A file
    # that can't be sent stops everything before anything is sent.
    # @return [Boolean] false after the error line
    def ingest_images(paths)
      @images = []
      return true if paths.empty?

      @image_dir = Dir.mktmpdir("chi-send-images")
      @images = paths.map { |path| ImageStore.ingest(@image_dir, path: path) }
      true
    rescue ImageStore::Error => e
      error_line("chi send: #{e.message}")
      false
    end

    # The images' files copied into the session, as the refs a turn takes.
    def upload_images(id) = @access.upload_images(id, @images, from: @image_dir)

    def with_images
      case @images.size
      when 0 then ""
      when 1 then " with 1 image"
      else " with #{@images.size} images"
      end
    end
  end
end
