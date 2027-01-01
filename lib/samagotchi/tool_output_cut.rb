# frozen_string_literal: true

require_relative "config"
require_relative "tool_output_files"

module Samagotchi
  # How ToolRunner cuts a tool's output that is longer than
  # max_tool_output_chars, by the tool's policy (POLICIES, by its built-in
  # name; any other tool gets :head).
  #
  # :head keeps the first chars and ends with head_line ("[cut: N of M
  # chars; read it in parts]"): read and every tool with no policy of its
  # own. A read of a text file says more (read_line): which of the file's
  # lines are shown whole and the start_line to read on from. memory_read's
  # cut (a memory.read_max_chars cap) ends with memory_line instead, which
  # says where the rest is (the memory's .md file, read with start_line):
  # memory_read has no parts.
  #
  # :head_tail_file (execute) keeps a short head and a long tail, whole
  # lines, with one gap line between them, and saves the whole output
  # (ToolOutputFiles, through the caller's +save+): a test run's verdict and
  # an error are at the end. The gap line names the saved file and the lines
  # left out of it, so the model reads or rg's it instead of running the
  # command again. execute's stdout and stderr are cut each on its own
  # (stdout gets about two thirds of the room), its exit line always kept.
  # The cut text still fits the cap, and comes from the content alone (no
  # clock): the same output gives the same text.
  #
  # :head_file (web_fetch, which can't fetch a part) keeps the first chars,
  # saves the tool's whole text the same way, its long lines wrapped
  # (ToolOutputFiles.wrap: a page's text is one line), and ends with
  # saved_line: the file and its line to read on from.
  #
  # :head_tail_ref (task_wait, delegate, delegate_result) cuts the same
  # way, as one block, and saves nothing: the whole is already in a file (a
  # task's log, the child's reply in its output/ folder), which the tool
  # gave with its text (Tools::RefText) and the gap line names.
  module ToolOutputCut
    # The per-output cap with nothing set (max_tool_output_chars).
    DEFAULT_MAX_CHARS = 10_000

    # The per-output cap both loops cut tool outputs to (and the emitted
    # tool call events carry): an explicit +override+ wins, then
    # max_tool_output_chars (Config). A non-positive value falls back to
    # DEFAULT_MAX_CHARS (there is intentionally no "unlimited": live UIs get
    # a bounded `output:` plus a truthful `output_truncated:` flag). The one
    # exception is memory_read, which ToolRunner leaves out of this cap
    # (memory.read_max_chars, 0: no fixed cap; a memory is read whole).
    # @return [Integer]
    def self.max_chars(override)
      parsed = (override || Config.get("max_tool_output_chars")).to_i
      parsed.positive? ? parsed : DEFAULT_MAX_CHARS
    end

    POLICIES = { "execute" => :head_tail_file, "task_wait" => :head_tail_ref, "delegate" => :head_tail_ref,
                 "delegate_result" => :head_tail_ref, "web_fetch" => :head_file }.freeze

    # The most chars of a :head_file text that are saved: under read's
    # hard limit (read.hard_max_bytes, 2 MB) at four bytes a char.
    SAVED_MAX_CHARS = 500_000

    # What a :head_tail_ref tool's file holds, for its gap line.
    REF_WHAT = { "task_wait" => "the task's whole output", "delegate" => "the child's whole reply",
                 "delegate_result" => "the child's whole reply" }.freeze

    # How every cut marker line opens: "[cut: N of M chars" or "[cut: N
    # chars" - head_line, memory_line and the gap lines all end the result
    # with one of these.
    CUT_OPEN = /\[cut: \d+(?: of \d+)? chars/

    # read_line's words after CUT_OPEN.
    READ_ON = /lines \d+-\d+ of \d+(?:-\d+)? shown; read on with start_line: \d+(?:, end_line: \d+)?/

    # A head cut's last line, as LLMContextStale recognizes a partial read
    # by it: head_line's (all a cut read had before read_line, in saved
    # sessions; still a read's with no whole line to show) or read_line's.
    # Kept in sync with both by its spec.
    HEAD_CUT = /#{CUT_OPEN}; (?:read it in parts|#{READ_ON})\]\z/

    # Is +line+ one of those markers on its own line? A body that only
    # mentions "[cut: ..." is not a cut result.
    def self.cut_marker_line?(line)
      line.to_s.strip.match?(/\A#{CUT_OPEN}[^\n]*\]\z/)
    end

    # What a web row keeps of a tool's output, on a reload
    # (MessageParts) and a mid-turn join (Bridge::TurnAccumulator): the
    # row shows 300 chars and the rest on hover. A longer one keeps its head
    # and tail (preview).
    WEB_PREVIEW_CHARS = 2000

    # The head's chars at most (execute.cut_head_chars): never more than a
    # quarter of the room; the tail gets the rest.
    HEAD_CHARS = 1000
    # A tail shorter than this isn't worth it: the cap is too small, and
    # the output gets the head cut.
    MIN_TAIL = 200

    # An execute that didn't finish: stopped, killed at the limit or
    # handed over (its result starts with an "Error:" or a "Still running"
    # line after the lead), or with no exit line last.
    UNFINISHED = /\A(?:ran as: [^\n]*\n)?\[execute\]\n(?:Error: |Still running at the )/

    # The marks of a text that is already a head-and-tail preview (execute's
    # own above execute.truncate_at_bytes): its saved copy isn't the whole
    # output.
    PREVIEW_MARK = "[TRUNCATED_PREVIEW_HEAD]"
    # execute's blocks (Tools::Execute#call): stdout, stderr, then the exit
    # line last (a hint in brackets may follow it). A killed or handed-over
    # command has none: its output isn't all there is. A command a signal
    # ended (a segfault, an OOM kill) has an exit line with no number
    # ("exit: "): it ended, so its output is all there is. The JS twin is
    # turn_html.js's EXIT_LINE; spec/fixtures/exit_lines.json holds the
    # cases both must answer alike (both specs run it).
    STDOUT_LABEL = "\nstdout:\n"
    STDERR_LABEL = "\nstderr:\n"
    EXIT_LINE = /\nexit: (?:-?\d+)?[^\n]*(?:\n\([^\n]*\))?\z/

    # The share of the room stdout gets when both blocks are cut.
    STDOUT_SHARE = Rational(2, 3)

    # A cut part: [from, length] of the output.
    Block = Data.define(:from, :length) do
      def to = from + length
    end

    module_function

    # @param tool [String, nil] the call's tool name
    # @return [Symbol] its policy
    def policy(tool) = POLICIES.fetch(tool.to_s, :head)

    # +output+ cut to +cap+ chars by +tool+'s policy.
    # @param save [#call, nil] (text, dry:) → ToolOutputFiles::Saved, or a
    #   String saying why it wasn't saved ("no session", "Errno::ENOSPC");
    #   dry: true only says where it would go. It writes only once the
    #   head-and-tail cut is known to fit the cap with that file's gap
    #   line: a cut that falls back to the head cut saves nothing.
    # @param head_chars [Integer] execute.cut_head_chars
    # @return [Array(String, Object)] the text the model gets, and what
    #   +save+ returned (nil when it wasn't called)
    # @param ref [String, nil] :head_tail_ref: the file the whole text is in
    # @param ref_stderr [String, nil] :head_tail_ref: its stderr's file, if apart
    # @param line [#call, nil] (kept, total) → the cut line of a :head cut
    #   (head_line when nil): memory_read's names the memory file
    # @param text_at [Integer] where the tool's own text starts in +output+
    # @param file_lines [Tools::Read::TextResult::Lines, nil] a read's: the
    #   file's lines that text holds
    # @param whole [Tools::WebFetch::CutText, nil] :head_file: the page
    #   when the tool cut it itself, so +output+ holds only its start
    def apply(output, cap:, tool:, save: nil, ref: nil, ref_stderr: nil, head_chars: HEAD_CHARS, line: nil, text_at: 0,
              file_lines: nil, whole: nil, keep_lines: 0)
      kind = policy(tool)
      if file_lines && (text = read_head(output, cap, file_lines, text_at))
        return [text, nil]
      end
      return head_file(output, cap, text_at, save, whole) if kind == :head_file
      return [head(output, cap, line: line, keep_lines: keep_lines), nil] if kind == :head || cap < MIN_TAIL * 3

      if kind == :head_tail_ref
        text = head_tail(output, cap: cap, blocks: [Block.new(from: 0, length: output.length)], head_chars: head_chars,
                                 gap: RefGap.new(output, ref, REF_WHAT.fetch(tool.to_s, "the whole output"),
                                                 stderr: ref_stderr))
        return [text || head(output, cap), nil]
      end

      blocks = execute_blocks(output)
      planned = save ? save.call(output, dry: true) : "no session"
      text = head_tail(output, cap: cap, blocks: blocks, head_chars: head_chars, gap: FileGap.new(output, planned))
      return [head(output, cap), nil] unless text
      return [text, planned] unless planned.is_a?(ToolOutputFiles::Saved)

      saved = save.call(output)
      return [text, saved] if saved.is_a?(ToolOutputFiles::Saved)

      # The write failed: the line says so instead, if that still fits.
      text = head_tail(output, cap: cap, blocks: blocks, head_chars: head_chars, gap: FileGap.new(output, saved))
      [text || head(output, cap), text ? saved : nil]
    end

    def unfinished?(output) = output.match?(UNFINISHED) || !output.match?(EXIT_LINE)

    # +output+ as a web row keeps it, at most +cap+ chars (a reload's
    # MessageParts, the Bridge's snapshot): a read's head (its view numbers
    # the lines from the first), any other tool's head and tail with a gap
    # line, as the model's cut keeps a test run's verdict and exit line.
    def preview(output, cap:, tool:)
      return output if output.length <= cap
      return output[0, cap] if tool.to_s == "read"

      head_tail(output, cap: cap, blocks: [Block.new(from: 0, length: output.length)], head_chars: HEAD_CHARS,
                                  gap: RefGap.new(output, nil, nil)) || output[0, cap]
    end

    # +output+ cut to +cap+ chars, the cut line included: the model knows
    # what it didn't get. A cap smaller than the line keeps +cap+ chars and
    # the line goes past it.
    # @param line [#call, nil] (kept, total) → the cut line, head_line when nil
    def head(output, cap, line: nil, keep_lines: 0)
      line ||= method(:head_line)
      keep = cap - line.call(cap, output.length).length
      if keep_lines.positive?
        prefix = output.lines.first(keep_lines).join
        keep = [keep, prefix.length].max
      end
      keep = cap unless keep.positive?
      "#{output[0, keep]}#{line.call(keep, output.length)}"
    end

    # A read's +output+ cut to +cap+ chars, read_line last. nil (the plain
    # head cut then) when that line would not help: no whole line fits
    # before it, or the cut is after the file's last line (in read's note of
    # a clamped end_line); or when it doesn't fit the cap.
    def read_head(output, cap, file_lines, text_at)
      longest = read_line(cap, output.length, file_lines, file_lines.last)
      keep = cap - longest.length
      return nil unless keep > text_at

      # A line cut in the middle isn't shown: reading on starts at it.
      next_line = file_lines.next_line(output[text_at...keep].count("\n"))
      next_line && "#{output[0, keep]}#{read_line(keep, output.length, file_lines, next_line)}"
    end

    # A cut read's last line: the file's lines shown whole, of the file's (or
    # of the asked range, 40-200), and the call that reads on from there.
    def read_line(kept, total, file_lines, next_line)
      to = file_lines.end_line
      "\n[cut: #{kept} of #{total} chars; lines #{file_lines.first}-#{next_line - 1} of " \
        "#{"#{file_lines.first}-" if to}#{file_lines.last} shown; read on with start_line: #{next_line}#{", end_line: #{to}" if to}]"
    end

    # The :head_file cut of +output+, whose tool's text starts at
    # +text_at+, and what +save+ returned. The file holds the text alone, no
    # lead. A +whole+ page never shows more than the tool gave of it.
    def head_file(output, cap, text_at, save, whole)
      text = whole ? whole.whole_text : output[text_at..]
      most = whole ? text_at + whole.shown_chars : output.length
      lines = ToolOutputFiles.wrap(text[0, SAVED_MAX_CHARS])
      total = text_at + text.length
      saved = save ? save.call(lines, dry: true) : "no session"
      if saved.is_a?(ToolOutputFiles::Saved)
        keep = [cap - saved_line(total, total, text, lines, saved, saved.lines).length, most].min
        saved = keep < MIN_TAIL ? "max_tool_output_chars is too small" : save.call(lines)
      end
      if saved.is_a?(ToolOutputFiles::Saved)
        next_line = ToolOutputFiles.wrapped_line_at(text, lines, keep - text_at)
        return ["#{output[0, keep]}#{saved_line(keep, total, text, lines, saved, next_line)}", saved]
      end

      reason = saved
      [head(output[0, most], cap, line: ->(kept, _) { "\n[cut: #{[kept, most].min} of #{total} chars; the rest wasn't saved (#{reason})]" }), reason]
    end

    # A :head_file cut's last line: where the text is, and the line of that
    # file the cut fell in.
    def saved_line(kept, total, text, lines, saved, next_line)
      what = text.length > SAVED_MAX_CHARS ? "its first #{SAVED_MAX_CHARS} chars are" : "the whole text is"
      wrapped = text.start_with?(lines) ? "" : ", long ones wrapped"
      "\n[cut: #{kept} of #{total} chars; #{what} saved in #{saved.path} (#{saved.bytes} bytes, #{saved.lines} lines#{wrapped}): " \
        "read it with start_line: #{next_line} or rg it]"
    end

    # memory_read's cut line: the rest is in the memory's file, which read
    # takes with start_line. +where+ names the memory dir(s) searched
    # ("the memory .md file" for one name, "the .md files" for a list or the
    # indexes).
    # @param dirs [Array<String>] the memories dirs searched
    # @param single [Boolean] one memory name was read
    # @return [#call] a +line+ for head/apply
    def memory_line(dirs, single:)
      what = single ? "the memory's .md file" : "the memories' .md files"
      lambda do |kept, total|
        "\n[cut: #{kept} of #{total} chars; the rest is in #{what} in #{dirs.join(" or ")}: read it with start_line]"
      end
    end

    def head_line(kept, total)
      "\n[cut: #{kept} of #{total} chars; read it in parts]"
    end

    # +output+ with each of +blocks+ that doesn't fit its share of the room
    # cut to its head and tail, a gap line between them (the first cut's
    # line +gap+.line, the next ones' +gap+.short). nil when the cap leaves
    # too little room.
    def head_tail(output, cap:, blocks:, head_chars:, gap:)
      fixed = output.length - blocks.sum(&:length)
      # Room for the gap lines (their longest numbers) and a newline each.
      room = cap - fixed - (gap.line_max.length + 2) - (blocks.size > 1 ? gap.short_max.length + 2 : 0)
      shares = shares(blocks.map(&:length), room)
      return nil unless shares

      text = +""
      at = 0
      first = true
      blocks.zip(shares).each do |block, share|
        text << output[at...block.from]
        at = block.to
        body = output[block.from, block.length]
        if body.length <= share
          text << body
          next
        end

        shown = cut_block(body, share, head_chars)
        return nil unless shown

        head_part, tail_part = shown
        left_out = Block.new(from: block.from + head_part.length, length: body.length - head_part.length - tail_part.length)
        text << head_part
        text << "\n" unless head_part.end_with?("\n") || head_part.empty?
        text << (first ? gap.line(left_out) : gap.short(left_out)) << "\n" << tail_part
        first = false
      end
      text << output[at..]
      text.length <= cap ? text : nil
    end

    # The room each block gets: stdout STDOUT_SHARE when both need cutting,
    # a block that needs less gives the rest to the other. nil when there
    # isn't room for a useful tail.
    def shares(lengths, room)
      return nil if room < MIN_TAIL
      return [room] if lengths.size == 1

      first = (room * STDOUT_SHARE).floor
      second = room - first
      if lengths[1] < second
        [room - lengths[1], lengths[1]]
      elsif lengths[0] < first
        [lengths[0], room - lengths[0]]
      else
        [first, second]
      end
    end

    # +body+'s head and tail within +share+ chars, each snapped to whole
    # lines when that keeps at least half of it. nil when the tail would
    # be shorter than MIN_TAIL.
    def cut_block(body, share, head_chars)
      head_size = [head_chars, share / 4].min
      tail_size = share - head_size
      return nil if tail_size < MIN_TAIL

      head_part = body[0, head_size]
      newline = head_part.rindex("\n")
      head_part = head_part[0, newline + 1] if newline && newline + 1 >= head_size / 2
      tail_part = body[-tail_size..]
      newline = tail_part.index("\n")
      tail_part = tail_part[(newline + 1)..] if newline && tail_part.length - newline - 1 >= tail_size / 2
      [head_part, tail_part]
    end

    # execute's stdout and stderr bodies, each cut on its own; any other
    # text (no "stdout:"/"stderr:" block: an error, a hand-over) is one.
    def execute_blocks(output)
      ends = output.match(EXIT_LINE)&.begin(0) || output.length
      stdout_at = output.index(STDOUT_LABEL)
      stderr_at = output.rindex(STDERR_LABEL, ends - STDERR_LABEL.length)
      stderr_at = nil if stderr_at && stdout_at && stderr_at < stdout_at
      blocks = []
      if stdout_at
        from = stdout_at + STDOUT_LABEL.length
        blocks << Block.new(from: from, length: [(stderr_at || ends) - from, 0].max)
      end
      blocks << Block.new(from: stderr_at + STDERR_LABEL.length, length: ends - stderr_at - STDERR_LABEL.length) if stderr_at
      blocks.empty? ? [Block.new(from: 0, length: output.length)] : blocks
    end

    # The gap line of a :head_tail_ref cut: the file the whole text is in.
    class RefGap
      def initialize(output, ref, what, stderr: nil)
        @output = output
        @ref = ref.to_s
        @what = what
        @stderr = stderr.to_s
      end

      def line(left_out)
        also = @stderr.empty? ? "" : " (its stderr in #{@stderr})"
        where = @ref.empty? ? "" : "; #{@what} is in #{@ref}#{also}: read it with start_line/end_line or rg it"
        "[cut: #{left_out.length} of #{@output.length} chars not shown#{where}]"
      end

      def short(left_out) = "[cut: #{left_out.length} chars not shown]"
      def line_max = line(Block.new(from: 0, length: @output.length))
      def short_max = short(Block.new(from: 0, length: @output.length))
    end

    # The gap lines of a :head_tail_file cut: where the whole output is
    # saved, and which of its lines the cut left out.
    class FileGap
      # @param saved [ToolOutputFiles::Saved, String] the saved file, or
      #   why there is none
      def initialize(output, saved)
        @output = output
        @saved = saved.is_a?(String) ? nil : saved
        @reason = saved.is_a?(String) ? saved : nil
      end

      # The first cut's line.
      def line(left_out)
        return "[cut: #{left_out.length} of #{@output.length} chars not shown; #{unsaved_note}]" unless @saved

        "[cut: #{lines_text(left_out)} of the saved file not shown (#{left_out.length} of #{@output.length} chars); " \
          "#{saved_note}]"
      end

      # A further cut's line, the file named by the first.
      def short(left_out)
        return "[cut: #{left_out.length} chars not shown]" unless @saved

        "[cut: #{lines_text(left_out)} of the saved file not shown (#{left_out.length} chars)]"
      end

      # The longest line and short line it can write (budgeting).
      def line_max = line(widest)
      def short_max = short(widest)

      private

      def widest = Block.new(from: 0, length: @output.length)

      def lines_text(left_out)
        return "lines #{lines_total}-#{lines_total}" if left_out.from.zero? && left_out.length == @output.length

        first = @output[0, left_out.from].count("\n") + 1
        last = @output[0, left_out.to].count("\n")
        last += 1 unless left_out.to.zero? || @output[left_out.to - 1] == "\n"
        "lines #{first}-#{[last, first].max}"
      end

      def lines_total = @saved.lines

      def where = "#{@saved.path} (#{@saved.bytes} bytes, #{@saved.lines} lines)"

      def saved_note
        if @output.include?(PREVIEW_MARK)
          "this preview is saved in #{where}; the full output wasn't kept: read the preview with " \
            "start_line/end_line or rg it"
        elsif ToolOutputCut.unfinished?(@output)
          "the output it printed is saved in #{where}: read it with start_line/end_line or rg it"
        else
          "the whole output is saved in #{where}: read it with start_line/end_line or rg it; don't rerun the command"
        end
      end

      def unsaved_note
        "the whole output wasn't saved (#{@reason}); to look past this, rerun with the output sent to a file " \
          "(cmd > /tmp/out.txt 2>&1) and read that"
      end
    end
  end
end
