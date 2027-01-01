# frozen_string_literal: true

require "json"
require_relative "tool_response"
require_relative "tool_ids"
require_relative "llm_context_edit"
require_relative "llm_context_stale"
require_relative "llm_context_strategy"
require_relative "llm/utf8_scrub"

module Samagotchi
  # What the model is sent of the stored conversation: the one step
  # between a session's messages and the three places that format them
  # for a request (KernelLoop#format_prompt and #warmup_prompt, the native
  # prompt; ChatLoop#wire_messages, the chat messages). A strategy may
  # change what is sent; the session keeps the originals.
  #
  # Under +none+ (the default) nothing changes: #messages returns the
  # conversation it was given, the same Array of the same entries, so the
  # prompt is byte for byte what it was before the view existed. The one
  # exception is the edits sent whatever the strategy
  # (LLMContextEdit::ALWAYS_SENT: a drop, a replace, chi's own cut): an
  # applied one is sent as its stub
  # under every strategy, none too; a conversation without one is still
  # returned as it is.
  #
  # Under a strategy of layers (:stale, :forget), each edit saved on a
  # tool_response entry (LLMContextEdit) that #sends? (applied, and its
  # kind one of the layers) sends that run's output as its stub. The entry stays where it
  # is, with its role and tool_call_id, so a call keeps its response and
  # the image plan (which indexes by entry) lines up. A stub keeps the
  # output's "[name]" lead (Gemma's prompt writes response:NAME from it),
  # and the run's images go with its text (images and image_counts kept
  # consistent). An entry the view can't split for sure (its runs don't
  # match its ids, or its images can't be told apart by run) is sent whole;
  # LLMContextBatch refuses an edit of such a run first (.stubbable?, the
  # check both share). The view only counts the runs: whatever saves an edit on a run checks
  # the entry's runs against its batch's call names first
  # (ToolResponse.runs_named), and the entry's content never changes.
  #
  # With the forget layer on, every output with a stored id is sent with
  # it after its lead, "[read]\n[#t41] …" (plan D2: only then), so the
  # model can name it to forget_outputs; a legacy entry's derived ids are
  # never shown (they can't be forgotten), nor is the id of a run that
  # doesn't pair with its call for sure (LLMContextStale.paired_runs: a
  # "ran as:" line, an output holding a run separator), which
  # forget_outputs can't name either. A forget's stub carries its
  # note once: the outputs one forget_outputs call forgot that follow one
  # another (no other output between them) point to the first one's
  # instead, and a forget's kept lines (LLMContextEdit#keep) follow its
  # stub. A forgotten output that isn't a read says how to restore it
  # (re-reading the file is a read's restore).
  class LLMContextView
    NONE = :none
    # The strategy's layers (LLMContextStrategy::LAYERS), not the edit
    # kinds (LLMContextEdit::KINDS): a kind no strategy names never
    # becomes a layer, whatever a caller passes as the strategy.
    LAYERS = LLMContextStrategy::LAYERS

    # The mark on a copy the formatters skip (a left-out step's entries).
    # Prompt reads the same key (it requires nothing of this file).
    LEFT_OUT = :left_out
    # The mark on a whole entry's stub copy: its text is a note (who made
    # the edit, its note, a replace's text), not the model's own words, so
    # Prompt escapes it as user text even in the model's role.
    EDITED = :edited

    # @return [Array<Symbol>] the layers; empty under none
    attr_reader :layers

    # Whether +entry+ (a view's copy) is left out of the request.
    def self.left_out?(entry) = entry[LEFT_OUT] == true

    # Whether +entry+ is a step's model entry: a model entry with calls (a
    # chat entry's tool_calls, a native entry's call markup).
    def self.step?(entry)
      return false unless entry.is_a?(Hash) && entry[:role].to_s == "model"
      return true if entry[:tool_calls].is_a?(Array) && !entry[:tool_calls].empty?

      !LLMContextStale.calls(entry).empty?
    end

    # The indexes of the results of the step whose model entry is at
    # +index+: the tool_response entries right after it.
    def self.step_results(conversation, index)
      results = []
      at = index + 1
      while conversation[at] && conversation[at][:role].to_s == "tool_response"
        results << at
        at += 1
      end
      results
    end

    # What +entries+ send, in chars: their contents (a parts list's text
    # parts) and their calls' names and arguments; a left-out entry sends
    # nothing. The chat loop's context estimate and the apply rule's payoff
    # count so.
    def self.chars(entries)
      entries.sum do |entry|
        next 0 if left_out?(entry)

        content = entry[:content]
        chars = if content.is_a?(Array)
                  # both-keys: a content part, symbols when made and strings after a reload
                  content.sum { |part| part.is_a?(Hash) ? (part[:text] || part["text"]).to_s.length : 0 }
                else
                  content.to_s.length
                end
        chars + Array(entry[:tool_calls]).sum do |call|
          call.is_a?(Hash) ? call[:name].to_s.length + call[:arguments].to_json.length : 0
        end
      end
    end

    # Whether the view can send the runs of the tool result at +index+
    # whose ids are +ids+ as their stubs: the one check the view (#edited)
    # and whatever saves an edit on a run (LLMContextBatch) share. An entry
    # whose runs don't match its ids (a joined output holding SEPARATOR +
    # "[x] "), or whose images can't be told apart by run (no
    # image_counts), is sent whole: an edit of one of its runs would be
    # saved and never applied.
    def self.stubbable?(conversation, index, ids)
      entry = LLM::Utf8Scrub.messages([conversation[index]]).first
      refs = ToolIds.refs_at(conversation, index)
      stubbed = refs.each_index.select { |run| ids.include?(refs[run].id) }
      !split(entry, refs.size, stubbed).nil?
    end

    # +entry+'s content as +count+ runs and what its images become with the
    # runs at +stubbed+ stubbed (:kept when none is), nil when the view
    # can't tell them apart (#stubbable?).
    # @return [Array(Array<ToolResponse::RunText>, Object), nil]
    def self.split(entry, count, stubbed)
      texts = ToolResponse.runs(entry[:content], count)
      return nil unless texts.size == count

      images = stubbed.empty? ? :kept : kept_images(entry, count, stubbed)
      images.nil? ? nil : [texts, images]
    end

    # The entry's [images, image_counts] without the stubbed runs' ones;
    # nil when they can't be told apart by run.
    def self.kept_images(entry, run_count, stubbed)
      images = Array(entry[:images])
      return [[], nil] if images.empty?
      return [[], nil] if run_count == 1

      counts = entry[:image_counts]
      return nil unless counts.is_a?(Array) && counts.size == run_count && counts.sum == images.size

      offset = 0
      kept = counts.each_with_index.flat_map do |count, run|
        slice = images[offset, count]
        offset += count
        stubbed.include?(run) ? [] : slice
      end
      [kept, counts.each_with_index.map { |count, run| stubbed.include?(run) ? 0 : count }]
    end

    # The view under +llm_context+'s strategy (LLMContextStrategy::Resolved,
    # a turn's TurnSettings#llm_context), none without one: what both loops
    # format the conversation through, so the warm-up warms the prompt the
    # next turn sends.
    # @return [LLMContextView]
    def self.for(llm_context)
      new(strategy: llm_context&.strategy || NONE)
    end

    # @param strategy [Symbol, Array<Symbol>] :none, or the layers
    def initialize(strategy: NONE)
      @layers = strategy == NONE ? [] : Array(strategy).map(&:to_sym) & LAYERS
    end

    def none? = layers.empty?

    def strategy = none? ? NONE : layers

    # Every loop's request starts here (ChatLoop#wire_messages, KernelLoop's
    # prompt and warm-up), so raw bytes in the history (a BINARY or invalid
    # UTF-8 String) are read as UTF-8 here, once, before any regex pass
    # (LLM::Utf8Scrub.messages: the stored entries stay as they are).
    # @param conversation [Array<Hash>] the stored entries, in order
    # @return [Array<Hash>] the entries to format
    def messages(conversation)
      conversation = LLM::Utf8Scrub.messages(conversation)
      return conversation if none? && conversation.none? { |entry| LLMContextEdit.always_sent_on?(entry) }

      group = Group.new
      group.paired = forget? ? LLMContextStale.paired_runs(conversation).to_set { |run| run.ref.id } : Set.new
      steps = left_out_steps(conversation)
      group.more = more_steps(steps)
      group.hidden = steps.flat_map(&:indexes).to_set
      group.last_model = (conversation.size - 1).downto(0).find do |at|
        conversation[at][:role].to_s == "model" && !group.hidden.include?(at)
      end
      sent = conversation.each_with_index.map { |entry, index| edited(conversation, entry, index, group) }
      steps.empty? ? sent : leave_out(conversation, sent, steps, group)
    end

    def forget? = layers.include?(:forget)

    # Whether +edit+ (an LLMContextEdit) is sent: the one rule for which
    # edits the view applies, applied and of one of the layers, or a kind
    # sent whatever the strategy (LLMContextEdit::ALWAYS_SENT).
    def sends?(edit) = edit.applied? && (LLMContextEdit::ALWAYS_SENT.include?(edit.kind) || layers.include?(edit.kind))

    # The forget whose stub carries the note the next forgotten output of
    # the same call points to: its first id and its note, author and stamp.
    # +paired+: the ids of the runs that pair with their calls; +more+: per
    # forget key, how many of its steps are left out (said once, on its
    # first sent stub; a key is taken out once said); +hidden+: the indexes
    # of left-out entries; +current+: the index of the entry being edited;
    # +last_model+: the index of the last model entry sent.
    Group = Struct.new(:first, :key, :paired, :more, :hidden, :current, :last_model)
    private_constant :Group

    # One left-out step: its model entry's and results' indexes, and the
    # model entry's edit (its kind, author, note and batch name the note).
    LeftOut = Data.define(:model, :results, :edit) do
      def indexes = [model, *results]

      # The edits of one call: its batch, else (an edit saved before
      # batches) its note, author and stamp, the view's forget key.
      def key = edit.batch || [edit.note, edit.by, edit.staged_at]
    end
    private_constant :LeftOut

    READ = "read"

    private

    def edited(conversation, entry, index, group)
      return whole_entry(entry, index, group) unless entry[:role].to_s == "tool_response"

      group.current = index

      edits = LLMContextEdit.on(entry).select { |_id, edit| sends?(edit) }
      return entry if edits.empty? && !forget?

      refs = ToolIds.refs_at(conversation, index)
      stubbed = refs.each_index.select { |run| edits.key?(refs[run].id) }
      shown = forget? ? refs.each_index.select { |run| group.paired.include?(refs[run].id) && !refs[run].derived? } : []
      return whole(entry, group) if stubbed.empty? && shown.empty?

      texts, images = self.class.split(entry, refs.size, stubbed)
      return whole(entry, group) unless texts

      texts = texts.each_with_index.map do |text, run|
        edit = edits[refs[run].id] if stubbed.include?(run)
        text = edit ? stub(text, edit, refs[run], group) : whole(text, group)
        shown.include?(run) ? with_id(text, refs[run].id) : text
      end
      sent = entry.merge(content: texts.map(&:text).join(ToolResponse::SEPARATOR))
      images == :kept ? sent : with_images(sent, images)
    end

    # A whole entry's sent edit (LLMContextEdit::SELF): one stub line in its
    # own role, without its saved blocks, thinking and images. A step's
    # model entry is left out with its results (#leave_out), or, in the safe
    # form (one of its results loaded tools, or holds no edit of the
    # step's call), keeps its calls with the stub for its text (R2-F2):
    # only a chat entry (its calls in tool_calls; a native entry's are in
    # its text, so it goes as it is), and never the last model entry sent
    # (a run stopped between steps: a step-limit Continue goes on from it,
    # and Messages wants its thinking back, ChatLoop#wire_messages'
    # last_calls).
    def whole_entry(entry, index, group)
      edit = LLMContextEdit.on(entry)[LLMContextEdit::SELF]
      return entry unless edit && sends?(edit)
      return entry if self.class.step?(entry) && !safe_form_stub?(entry, index, group)

      # A note's text is never a literal-preserved line's (a recovery
      # message's): it takes the escape.
      entry.merge(content: edit.stub(whole: true), EDITED => true)
           .except(:anthropic_content, :thinking, :images, :image_counts, :preserve_literals)
    end

    # Whether a step's model entry with a sent SELF edit is sent with its
    # calls and the stub for its text (#whole_entry).
    def safe_form_stub?(entry, index, group)
      calls = entry[:tool_calls]
      calls.is_a?(Array) && !calls.empty? && !group.hidden.include?(index) && index != group.last_model
    end

    # The steps whose every part holds a sent edit: the model entry's SELF
    # edit and an edit on each of its results' runs, none of them a result
    # that loaded tools.
    # @return [Array<LeftOut>]
    def left_out_steps(conversation)
      conversation.each_with_index.filter_map do |entry, index|
        next unless entry[:role].to_s == "model" && entry[:edits].is_a?(Hash)

        edit = LLMContextEdit.on(entry)[LLMContextEdit::SELF]
        next unless edit && sends?(edit) && self.class.step?(entry)

        results = self.class.step_results(conversation, index)
        next if results.empty? || !results.all? { |at| results_sent?(conversation, at, edit) }

        LeftOut.new(model: index, results: results, edit: edit)
      end
    end

    # Whether every run of the result at +index+ holds a sent edit of the
    # same call as the model entry's SELF edit (+own+: its batch, else the
    # view's key) and it loaded no tools. A result edit of another call (the
    # user's own drop of an output after a partial restore, a stale stub)
    # never completes a step: the step goes in the safe form.
    def results_sent?(conversation, index, own)
      entry = conversation[index]
      return false if entry[ToolResponse::LOADED].is_a?(Array) && !entry[ToolResponse::LOADED].empty?

      edits = LLMContextEdit.on(entry)
      ToolIds.refs_at(conversation, index).all? do |ref|
        (edit = edits[ref.id]) && sends?(edit) && same_call?(edit, own)
      end
    end

    def same_call?(edit, own)
      own.batch ? edit.batch == own.batch : [edit.note, edit.by, edit.staged_at] == [own.note, own.by, own.staged_at]
    end

    # Per forget key, the steps of it left out.
    def more_steps(steps)
      steps.select { |step| step.edit.kind == :forget }.group_by(&:key).transform_values(&:size)
    end

    # +sent+ with the left-out steps' copies marked (no images), and each
    # batch's note line on the nearest sent result before its steps in
    # their turn: one line per batch per turn, in the order made. A forget
    # whose first stub said its count needs none.
    def leave_out(conversation, sent, steps, group)
      steps.each { |step| step.indexes.each { |at| sent[at] = sent[at].merge(LEFT_OUT => true).except(:images, :image_counts) } }
      lines = Hash.new { |hash, key| hash[key] = [] }
      steps.group_by { |step| [step.key, turn_start(conversation, step.model)] }
           .sort_by { |(_, _), group_steps| order(group_steps.first.edit) }
           .each do |(key, start), group_steps|
             edit = group_steps.first.edit
             next if edit.kind == :forget && !group.more.key?(key)

             anchor = anchor(sent, start, group_steps.first.model)
             lines[anchor] << note_line(edit, group_steps.size) if anchor
           end
      lines.each { |at, added| sent[at] = sent[at].merge(content: [sent[at][:content].to_s, *added].join("\n")) }
      sent
    end

    def order(edit) = [edit.applied_at.to_s, edit.staged_at.to_s, edit.batch.to_s]

    def note_line(edit, count)
      return "#{edit.stub(whole: true)} · #{LLMContextEdit.steps(count)} left out" if edit.kind == :forget

      LLMContextEdit.steps_line(edit.by, edit.note, count)
    end

    # Where the turn holding +index+ starts: the entry after its opener (a
    # user message with no kind, or an entry that starts a turn); 0 for
    # none. A user-role entry with a kind (a steer, a merged input, a
    # recovery line) sits inside the turn.
    def turn_start(conversation, index)
      at = index - 1
      at -= 1 while at >= 0 && !opener?(conversation[at])
      at + 1
    end

    def opener?(entry)
      entry[:turn_start] == true || (entry[:role].to_s == "user" && entry[:kind].to_s.empty?)
    end

    # The nearest sent tool result before +index+, from +start+ on.
    def anchor(sent, start, index)
      (index - 1).downto(start).find { |at| sent[at][:role].to_s == "tool_response" && !self.class.left_out?(sent[at]) }
    end

    # +sent+ as it is: an output between two forgotten ones ends their run.
    def whole(sent, group)
      group.key = nil
      sent
    end

    # The run's text with its id after its lead.
    def with_id(text, id)
      text.with(body: "[##{id}] #{text.body}")
    end

    def stub(text, edit, ref, group)
      lead = text.name ? "[#{text.name}] " : ""
      ToolResponse::RunText.new(name: text.name, lead: lead, body: stub_body(text, edit, ref, group))
    end

    # A stale stub's note; a forget's note (or, after the first of its
    # call's forgotten outputs in a row, a pointer to that one), its
    # restore hint (not for a derived id: it names nothing the model can
    # restore) and its kept lines.
    def stub_body(text, edit, ref, group)
      return whole(edit.stub, group) unless edit.kind == :forget

      key = [edit.note, edit.by, edit.staged_at]
      if group.key == key
        head = "(forgotten with #{group.first}: see its note)"
      else
        group.first = ref.id
        group.key = key
        head = edit.stub
      end
      head += " [restore: #{ref.id}]" unless text.name == READ || ref.derived?
      head += more_left_out(edit, group)
      [head, *kept_lines(text.body, edit.keep, edit.keep_offset)].join("\n")
    end

    # " · 2 more steps left out" on the first sent stub of a forget whose
    # other steps are left out (said once).
    def more_left_out(edit, group)
      return "" if group.more.nil? || group.more.empty? || group.hidden.include?(group.current)

      key = edit.batch || [edit.note, edit.by, edit.staged_at]
      count = group.more.delete(key)
      count ? LLMContextEdit.more_steps(count) : ""
    end

    # The kept ranges of +body+'s lines, each under a "lines A-B kept:"
    # line, A and B as the model named them (+offset+ past the body's own:
    # a ranged read's file lines); a range is cut to the body, one wholly
    # outside it goes.
    def kept_lines(body, keep, offset)
      lines = body.lines
      keep.filter_map do |first, last|
        from = [first - offset, 1].max
        to = [last - offset, lines.size].min
        next if from > to

        "lines #{from + offset}-#{to + offset} kept:\n#{lines[(from - 1)..(to - 1)].join.chomp}"
      end
    end

    def with_images(entry, (images, counts))
      return entry.except(:images, :image_counts) if images.empty?

      entry.merge(images: images, image_counts: counts)
    end
  end
end
