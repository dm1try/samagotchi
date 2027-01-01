# frozen_string_literal: true

require_relative "context_status"
require_relative "llm_context_apply"
require_relative "llm_context_batch"
require_relative "llm_context_edit"
require_relative "llm_context_listing"
require_relative "llm_context_notice"
require_relative "llm_context_stale"
require_relative "llm_context_view"
require_relative "log"
require_relative "token_usage"
require_relative "tool_output_files"
require_relative "tool_response"

module Samagotchi
  # chi's own cut of the context: old tool outputs are sent as short
  # pointers that say where the whole text is, so a turn goes on where it
  # would not fit the model's window any more, or stays near the budget the
  # user set. Old outputs only: never a message, an answer, a call, or what
  # .protection_reason names.
  #
  # .limit, .pointer and .plan are the rules, and pure: they read a
  # conversation and build a value. .make! does one cut (ToolHost
  # #cut_llm_context! calls it for both loops), when a run's Trigger says so.
  module LLMContextCut
    # Tools whose output carries skills or tool-discovery rules, rather than
    # the model's own work.
    KEEP_TOOLS = %w[memory_read find_tools].freeze
    READ = "read"
    MIN_SAVING_CHARS = 400
    RECENT_PCT = 0.15
    MIN_RECENT_STEPS = 5
    MIN_FREED_PCT = 0.20
    EXECUTE_TAIL_CHARS = 200
    # What the answer needs of a window: this share, at most this many
    # tokens (what chi lets an answer have where a host asks for a number).
    ROOM_PCT = 0.20
    MAX_ROOM = 32_768

    # Where a cut is made: a request of +tokens+ or more, and the reason a
    # reader sees (+why+: :window or :budget).
    Limit = Data.define(:tokens, :why)

    # One output a plan shortens: its run (LLMContextStale::PairedRun), the
    # +text+ the model reads after the output's "[name]" lead, and the
    # +path+ its whole text goes to (nil for a read: its file is there).
    Output = Data.define(:run, :text, :path) do
      def id = run.ref.id
      def index = run.index
      # What is sent for it, with the "[name] " lead the view adds.
      def sent_chars = "[#{run.call[:name]}] ".length + text.length
      def saving = run.text.length - sent_chars
    end

    # What one plan would do. +outputs+ in conversation order; none for a
    # plan that holds (too little to free). +kept_steps+: the newest steps
    # it leaves whole; +protected+: how many older outputs were kept back,
    # by the first reason.
    Plan = Data.define(:outputs, :freed_tokens, :kept_steps, :protected) do
      def initialize(outputs: [], freed_tokens: 0, kept_steps: 0, protected: {})
        super(outputs: outputs.freeze, freed_tokens: freed_tokens, kept_steps: kept_steps, protected: protected.sort.to_h.freeze)
      end

      def made? = !outputs.empty?
      def held? = !made?
    end

    # When a run's requests are cut: one per run, asked before each request
    # and after a refusal (LLMContextPass). It compares the size with
    # .limit, and remembers a hold, so the log has it once.
    class Trigger
      # @param budget [Integer, nil] the budget to cut at, in tokens
      # @yieldparam conversation, limit:, size:, window:, refused:, log_hold:… (.make!'s)
      # @yieldreturn [Boolean] whether something was cut
      def initialize(budget: nil, &make)
        @budget = budget
        @make = make
        @held = false
      end

      # @param size [Integer] the request's estimated tokens
      # @param window [Integer, nil] the model's real window
      # @param refused [Boolean] the host refused the request as too long:
      #   there is no limit to ask, something has to go
      # @return [Boolean] whether something was cut
      def call(conversation, size:, window:, refused: false, **)
        limit = LLMContextCut.limit(window: window, budget: @budget)
        return @held = false unless refused || (limit && size >= limit.tokens)

        made = @make.call(conversation, limit: limit, size: size, window: window, refused: refused, log_hold: !@held, **) ? true : false
        @held = !made
        made
      end
    end

    module_function

    # The smaller of the window less the answer's room and the budget. An
    # unknown +window+ is nil (chi's default is a guess); a budget over the
    # window, or inside the room, leaves the window's limit.
    # @return [Limit, nil] nil without a window and a budget
    def limit(window:, budget:)
      limits = []
      limits << Limit.new(tokens: window - [MAX_ROOM, (window * ROOM_PCT).round].min, why: :window) if window
      limits << Limit.new(tokens: budget, why: :budget) if budget
      limits.min_by(&:tokens)
    end

    # What the model reads in place of +run+'s output, after its "[name]"
    # lead: the same run and +path+ give the same bytes (no time, batch id or
    # count of anything else in it). +path+: where the whole text is; not
    # needed for a read. Only execute keeps its end, from a line start when
    # that leaves enough.
    def pointer(run, path: nil)
      name = run.call[:name].to_s
      tail = name == "execute" ? tail_from_line(body_of(run), EXECUTE_TAIL_CHARS) : ""
      pointer_text(name, run.text.length, path, tail)
    end

    # The output's own text, without its "[name]" lead (what a file of it holds).
    def body_of(run) = run.text.sub(ToolResponse::LEAD, "")

    # Plans a cut without changing +conversation+. The newest steps whose
    # outputs fit RECENT_PCT of the base stay, at least MIN_RECENT_STEPS; a
    # plan that frees less than MIN_FREED_PCT of it holds. The base is
    # +limit+, or the request's +size+ when that is smaller or no limit is
    # known (both tokens). After a refusal (+refused+) a plan that would hold
    # keeps only the last step instead and has no minimum: the other choice
    # there is a failed turn.
    # @param pinned [#include?] the pinned outputs' ids
    # @param running_tasks [Enumerable<String>] the ids of tasks still running
    # @param file [#call, nil] the path a run's whole text would be saved at,
    #   nil when it can't be (that output stays whole; nil: none can)
    # @param root [String] the folder a read's relative path starts from
    # @return [Plan]
    def plan(conversation, limit:, size:, pinned: Set.new, protect_steps: 0, running_tasks: [], refused: false, file: nil,
             root: Dir.pwd)
      runs = LLMContextStale.paired_runs(conversation)
      return Plan.new if runs.empty?

      base = [limit, size].compact.min
      protection = Protection.new(pinned: pinned, running_tasks: running_tasks.map(&:to_s).reject(&:empty?),
                                  reads: LLMContextStale.protected_ids(conversation, steps: [protect_steps.to_i, 0].max, root: root),
                                  user_answers: LLMContextListing.user_answers(conversation))
      found = shorten(conversation, runs, recent_steps(conversation, runs, base), protection, file)
      return found if found.made? && found.freed_tokens >= base * MIN_FREED_PCT
      return found.with(outputs: [], freed_tokens: 0) unless refused

      shorten(conversation, runs, [runs.last.step], protection, file)
    end

    # What a cut needs of its session: the folder its files go to (nil: only
    # reads can go), the folder paths start from, the pinned outputs' ids,
    # the steps whose edited files' reads stay, the ids of the tasks still
    # running, the turn's LLM context layers (what the sizes are measured
    # under) and its model, for the log.
    Place = Data.define(:session_dir, :cwd, :pinned, :protect_steps, :running_tasks, :layers, :model)

    # What the model reads on the tail after a cut.
    LINE = "#{ContextStatus::LINE_PREFIX}chi removed the text of %<outputs>d old tool outputs to save space; you can't see it " \
           "any more. Before you state or use a detail of one, read it again: each one says where. The user's messages, " \
           "your answers and your last %<steps>d steps are whole.]".freeze

    # Cuts +conversation+ (a loop's own copy of the entries) as .plan says:
    # the whole texts to files, the pointers as one batch of edits, a line
    # for the model on the tail, the ✂ row and one llm_context_cut log
    # record. A cut that holds changes nothing. An output whose file can't
    # be written stays whole.
    # @param place [Place]
    # @param limit [Limit, nil] nil when none is known (after a refusal)
    # @param size [Integer] the request's estimated tokens
    # @param window [Integer, nil] the model's window, for the log
    # @param refused [Boolean] the host refused the request as too long
    # @param log_hold [Boolean] log a hold too (once when it starts: the caller knows)
    # @return [Boolean] whether something was cut
    def make!(conversation, place, limit:, size:, window: nil, iteration: nil, refused: false, emit: nil, log_hold: true)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      plan = plan(conversation, limit: limit&.tokens, size: size, refused: refused, pinned: place.pinned,
                                protect_steps: place.protect_steps, running_tasks: place.running_tasks, root: place.cwd || Dir.pwd,
                                file: place.session_dir && ->(run) { planned_file(place, run).path })
      why = refused ? :overflow : limit.why
      record = { why: why, limit: limit&.tokens, before: size, window: window, kept_steps: plan.kept_steps,
                 protected: plan.protected.map { |reason, count| "#{reason}:#{count}" }.join(","), iteration: iteration, model: place.model }
      outputs = saved(place, plan.outputs)
      if outputs.empty?
        Log.info(:model, "llm_context_cut", **record, outputs: 0, held: true) if log_hold
        return false
      end

      result = save_edits(conversation, place, outputs)
      conversation << { role: "system", kind: ContextStatus::LINE_KIND,
                        content: format(LINE, outputs: outputs.size, steps: plan.kept_steps) }
      freed = tokens(result.freed_chars)
      Log.info(:model, "llm_context_cut", **record, after: size - freed, freed: freed, tail: tokens(result.tail_chars),
                                                    outputs: outputs.size, batch: result.batch_id, entry: outputs.first.index,
                                                    seconds: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(3))
      emit_row(emit, conversation, result, why, limit, place) if emit
      true
    end

    def planned_file(place, run) = ToolOutputFiles.planned_cut(place.session_dir, body_of(run), tool: run.call[:name])
    private_class_method :planned_file

    # The +outputs+ whose whole text the model can read again: a read's file
    # is there, the others' are written here.
    def saved(place, outputs)
      failed = []
      kept = outputs.select do |output|
        next true unless output.path

        ToolOutputFiles.save_cut(place.session_dir, body_of(output.run), tool: output.run.call[:name])
      rescue SystemCallError, IOError => e
        failed << e
        false
      end
      unless failed.empty?
        Log.warn(:model, "llm_context_cut_unsaved", outputs: failed.size, error: failed.first.class.name, message: failed.first.message)
      end
      kept
    end
    private_class_method :saved

    def save_edits(conversation, place, outputs)
      texts = outputs.to_h { |output| [output.id, output.text] }
      op = LLMContextBatch::Op.new(kind: LLMContextEdit::CUT, refs: texts.keys, texts: texts)
      weigh = ->(pairs) { LLMContextApply.weigh(conversation, layers: place.layers, edits: pairs) }
      LLMContextBatch.call(conversation, LLMContextBatch::Request.new(ops: [op], note: ""), actor: LLMContextStale::BY, weigh: weigh)
    end
    private_class_method :save_edits

    # The cut's ✂ row; one that can't be built never breaks the turn.
    def emit_row(emit, conversation, result, why, limit, place)
      outcome = LLMContextApply::Outcome.new(applied: result.places.map(&:last), staged: 0, freed_chars: result.freed_chars,
                                             tail_chars: result.tail_chars, why: why, places: result.places)
      emit.call(LLMContextNotice.event(conversation, outcome, moment: :request, cwd: place.cwd || Dir.pwd, budget: limit&.tokens))
    rescue StandardError => e
      Log.warn(:model, "llm_context_notice_failed", error: e.class.name, message: e.message)
    end
    private_class_method :emit_row

    def tokens(chars) = (chars / TokenUsage::CHARS_PER_TOKEN).ceil
    private_class_method :tokens

    # What keeps an old output whole besides its own shape.
    Protection = Data.define(:pinned, :running_tasks, :reads, :user_answers)
    private_constant :Protection

    # The plan that shortens what it may of the steps before +kept+ (the
    # steps left whole), whatever it frees.
    def shorten(conversation, runs, kept, protection, file)
      boundary = kept.min
      counts = Hash.new(0)
      count_unpaired(conversation, runs, boundary, counts)
      outputs = runs.select { |run| run.step < boundary }.filter_map do |run|
        found = protection_reason(run, conversation, protection) || output_for(run, file)
        next found if found.is_a?(Output)

        counts[found] += 1
        nil
      end
      Plan.new(outputs: outputs, freed_tokens: (outputs.sum(&:saving) / TokenUsage::CHARS_PER_TOKEN).floor,
               kept_steps: kept.size, protected: counts)
    end
    private_class_method :shorten

    # +run+ as its pointer, or why it stays whole: no file for its text, or
    # too little to save.
    # @return [Output, Symbol]
    def output_for(run, file)
      return :small if run.text.length < MIN_SAVING_CHARS

      path = file&.call(run) unless read?(run)
      return :no_file unless path || read?(run)

      output = Output.new(run: run, text: pointer(run, path: path), path: path)
      output.saving < MIN_SAVING_CHARS ? :small : output
    end
    private_class_method :output_for

    def read?(run) = run.call[:name].to_s == READ
    private_class_method :read?

    # It tells the model that it can't see the text, that its memory of it may
    # be wrong, and to read it again first: after a softer text ("read it again
    # if you need it") models stated false details of outputs they had lost.
    def pointer_text(name, whole_chars, path, tail)
      again = name == READ ? "Read the file again" : "Read #{path}"
      what, gone = if tail.empty?
                     ["removed by chi to save space: #{whole_chars} characters", "this text"]
                   else
                     ["shortened by chi to save space: #{whole_chars} characters, and only the end is shown below", "the rest"]
                   end
      text = "(#{what}. You can't see #{gone} any more, and what you remember of it may be wrong. " \
             "#{again} before you state or use any detail of it.)"
      tail.empty? ? text : "#{text}\n…its end:\n#{tail}"
    end
    private_class_method :pointer_text

    def tail_from_line(body, size)
      tail = body[-size..] || body
      newline = tail.index("\n")
      # As ToolOutputCut does for execute: snap to a later line when that
      # still keeps at least half of the requested tail.
      tail = tail[(newline + 1)..] if newline && tail.length - newline - 1 >= size / 2
      tail
    end
    private_class_method :tail_from_line

    # The newest steps a cut leaves whole, newest first. A giant newest step
    # stays too: the minimum is in steps, not a promise that they fit.
    def recent_steps(conversation, runs, base)
      left = base * RECENT_PCT * TokenUsage::CHARS_PER_TOKEN
      runs.group_by(&:step).sort.reverse.each_with_object([]) do |(step, outputs), kept|
        left -= outputs.sum { |run| sent_run_chars(conversation, run) }
        break kept if left.negative? && kept.size >= MIN_RECENT_STEPS

        kept << step
      end
    end
    private_class_method :recent_steps

    # The chars currently sent for a run. Applied edits are already stubs;
    # staged edits have not reached a request and leave the output whole.
    def sent_run_chars(conversation, run)
      edit = LLMContextEdit.on(conversation[run.index])[run.ref.id]
      return run.text.length unless edit&.applied?

      "[#{run.call[:name]}] ".length + edit.stub.length
    end
    private_class_method :sent_run_chars

    def protection_reason(run, conversation, protection)
      id = run.ref.id
      return :derived if run.ref.derived?
      return :keep_tool if KEEP_TOOLS.include?(run.call[:name].to_s)
      return :user_answer if protection.user_answers.include?(id)
      return :pinned if protection.pinned.include?(id)
      return :protected_read if protection.reads.include?(id)
      return :already_edited if LLMContextEdit.on(conversation[run.index]).key?(id)
      return :images if images?(conversation[run.index], run)
      # A task's id can be anywhere in the text (task_list, a hand-over).
      return :running_task if protection.running_tasks.any? { |task| run.text.include?(task) }
      return :unpairable unless LLMContextView.stubbable?(conversation, run.index, [id])

      nil
    end
    private_class_method :protection_reason

    def images?(entry, run)
      counts = entry[:image_counts]
      counts.is_a?(Array) ? counts[run.ref.run].to_i.positive? : !Array(entry[:images]).empty?
    end
    private_class_method :images?

    def count_unpaired(conversation, runs, boundary, counts)
      paired = runs.group_by(&:index)
      step = 0
      conversation.each_with_index do |entry, index|
        if entry[:role].to_s == "model" && !LLMContextStale.calls(entry).empty?
          step += 1
        end
        next unless entry[:role].to_s == "tool_response" && step < boundary

        present = paired[index]&.map { |run| run.ref.id } || []
        ToolIds.refs_at(conversation, index).each do |ref|
          next if present.include?(ref.id)

          counts[ref.derived? ? :derived : :unpairable] += 1
        end
      end
    end
    private_class_method :count_unpaired
  end
end
