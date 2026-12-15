# frozen_string_literal: true

module Samagotchi
  # A tool batch and the conversation entries its results become, for both
  # loops. The calls run through ToolRunner between the dispatch events;
  # what the model gets back is per format: the native loop answers a batch
  # with ONE tool_response (#joined), the chat loop each call with its own,
  # paired by tool_call_id (#single). Both feed the capped outputs
  # (max_tool_output_chars; memory_read's is memory.read_max_chars).
  module ToolResponse
    SEPARATOR = "\n\n---\n\n"
    # Saved with a result for the web's reload (a plugin tool's params line,
    # label and row refs, an edit/write's diff), for the LLMContextView (each
    # run's chi-owned id, ToolIds, and a strategy's edits by id,
    # LLMContextEdit) and for WorkingSet (a file run's stamp, ToolRun#stamp);
    # the prompt never renders them.
    SAVED_KEYS = %i[tool_params tool_labels tool_diffs tool_refs tool_ids tool_stamps tool_found edits].freeze
    # The tools a chat result loaded (#single), saved with it.
    LOADED = :loaded
    # A run's "[name]" lead: the name, then a newline, a space or the end.
    LEAD = /\A\[([^\]\s]+)\](?:\n| |\z)/

    # One run's text in a joined entry: its "[name]" lead (with what
    # follows it) and the rest. A part without a lead has no name and an
    # empty lead.
    RunText = Data.define(:name, :lead, :body) do
      def text = "#{lead}#{body}"
    end

    module_function

    # Runs +calls+ in order (ToolRunner#run each), yielding each run and its
    # index as it finishes. +emit+ takes the dispatch events, the runner's
    # own go to +on_stream_event+. An Interrupt (Ctrl-C) mid-batch yields an
    # #interrupted run for every call left (the one it cut short too), so
    # the loop's conversation answers each call, then goes on up: the turn
    # keeps its progress (Engine#ctrl_c_messages). +context+: the calls'
    # turn (TurnContext), each run's (ToolRunner#run). +ids+: the calls'
    # ToolIds, in call order (ToolIds.next_ids before the batch: the ids the
    # entries are saved under), each on its run's tool events; nil: none.
    # @return [Array<ToolRun>] the runs
    def run_batch(runner, calls, context:, iteration:, emit:, on_stream_event:, cap:, ids: nil)
      # Before anything can be interrupted: the rescue counts it.
      runs = []
      emit.call({ type: :tool_dispatch_started, iteration: iteration, call_count: calls.length })
      calls.each_with_index do |call, index|
        runs << runner.run(call, context: context, iteration: iteration, call_index: index + 1, call_count: calls.length,
                                 on_stream_event: on_stream_event, max_tool_output_chars: cap, tool_id: ids&.[](index))
        yield runs.last, index if block_given?
      end
      emit.call({ type: :tool_dispatch_completed, iteration: iteration, call_count: calls.length })
      runs
    rescue Interrupt
      calls.each_with_index.drop(runs.size).each { |call, index| yield interrupted(call[:name]), index } if block_given?
      raise
    end

    # The result of a call an Interrupt cut short (or never started): the
    # model reads that it may have partly run.
    def interrupted(name)
      text = interrupted_text(name)
      ToolRun.new(output: text, capped_output: text)
    end

    INTERRUPTED = "Interrupted (Ctrl-C) before it returned: it may have partly run."

    def interrupted_text(name) = "[#{name}] #{INTERRUPTED}"

    # Whether +content+ is an #interrupted result, whatever tool it names
    # (an aliased call's saved name is the model's, the text the tool's).
    def interrupted_text?(content) = content.to_s.match?(/\A\[[^\]\s]+\] #{Regexp.escape(INTERRUPTED)}\z/)

    # The runs' activity, for the turn's tool list (none for a call whose
    # dispatcher raised).
    def activities(runs)
      runs.filter_map(&:activity)
    end

    # The native loop's entry for a batch: the capped outputs joined, every image
    # in call order with how many each call returned (the web's reload puts
    # each on its own tool row), and the saved-only fields one per call:
    # +ids+ (ToolIds.next_ids) as tool_ids.
    def joined(runs, ids:)
      images = runs.flat_map { |run| Array(run.images) }
      entry = { role: "tool_response", content: runs.map(&:capped_output).join(SEPARATOR) }
      unless images.empty?
        entry[:images] = images
        entry[:image_counts] = runs.map { |run| Array(run.images).size }
      end
      saved = { tool_params: runs.map(&:shown_params), tool_labels: runs.map(&:shown_label),
                tool_diffs: runs.map(&:diff), tool_refs: runs.map(&:refs), tool_stamps: runs.map(&:stamp),
                tool_found: runs.map(&:found) }
      saved.each { |key, values| entry[key] = values if values.any? { |value| value && (!value.respond_to?(:empty?) || !value.empty?) } }
      entry[:tool_ids] = ids
      entry
    end

    # The chat loop's entry for one call: its capped output, paired with the
    # call by +tool_call_id+, and its chi-owned id (a one-id +ids+, as
    # #joined's tool_ids) and its stamp (a one-stamp tool_stamps, likewise:
    # read by the run's place); a find_tools hit's +loaded+ names (saved on
    # every chat backend: a wire that loads tools renders them,
    # LLM::AnthropicWire).
    def single(run, tool_call_id:, ids:)
      entry = { role: "tool_response", content: run.capped_output, tool_call_id: tool_call_id }
      entry[:images] = run.images if run.images&.any?
      entry[:tool_params] = run.shown_params if run.shown_params
      entry[:tool_labels] = run.shown_label if run.shown_label
      entry[:tool_diffs] = run.diff if run.diff
      entry[:tool_refs] = run.refs if run.refs
      entry[:tool_ids] = ids
      entry[:tool_stamps] = [run.stamp] if run.stamp
      entry[:tool_found] = [run.found] if run.found&.any?
      entry[LOADED] = run.loaded if run.loaded&.any?
      entry
    end

    # An entry's +content+ as +count+ runs, the way the LLMContextView
    # sends them: one run is the whole content (its lead when it opens
    # with one), more are #split's. The count may not match (#runs_named
    # checks the parts).
    # @return [Array<RunText>]
    def runs(content, count)
      return split(content, -1) unless count == 1

      run = split(content, -1).first
      return [RunText.new(name: nil, lead: "", body: content.to_s)] unless run&.name

      [RunText.new(name: run.name, lead: run.lead, body: content.to_s.delete_prefix(run.lead))]
    end

    # +content+'s runs (#runs) when they are a batch's whose calls are
    # +names+, in order: as many parts as calls, each opening with its
    # call's "[name]" lead; nil when not. The part count alone can be
    # fooled: a "ran as:" line before a lead (ToolRunner, a corrected call)
    # merges that run into the one before it, and an output holding
    # SEPARATOR + "[x] " adds a part, and the two cancel out. So whatever
    # changes a run of an entry (a strategy's edit, LLMContextView) checks
    # the names first.
    # @return [Array<RunText>, nil]
    def runs_named(content, names)
      parts = runs(content, names.size)
      parts.map(&:name) == names.map(&:to_s) ? parts : nil
    end

    # A joined entry's +content+ split into its runs (RunText), by the
    # SEPARATOR heuristic: a part that opens with a "[name]" lead starts a
    # run, any other part is the previous run's own text (the first one a
    # run without a name). +limit+ goes to String#split (-1 keeps trailing
    # empty parts, so the texts join back to +content+).
    # @return [Array<RunText>]
    def split(content, limit = 0)
      content.to_s.split(SEPARATOR, limit).each_with_object([]) do |part, runs|
        if (match = part.match(LEAD))
          runs << RunText.new(name: match[1], lead: match[0], body: match.post_match)
        elsif runs.empty?
          runs << RunText.new(name: nil, lead: "", body: part)
        else
          runs[-1] = runs.last.with(body: "#{runs.last.body}#{SEPARATOR}#{part}")
        end
      end
    end
  end
end
