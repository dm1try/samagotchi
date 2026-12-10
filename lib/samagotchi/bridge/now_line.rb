# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "../atomic_file"
require_relative "../answer_text"
require_relative "../tool_names"

module Samagotchi
  class Bridge
    # Where the session stands, in one line, for the session cards: the
    # running turn's step and the last turn's answer, as now.json in the
    # session's folder (chi web's session hub watches files, not workers;
    # Web::SessionNow reads it). A persistent observer, like PendingCard
    # (Bridge::FileObservers): never breaks a turn.
    #
    #   {phase: "running", text, tool, at, turn_id}: the turn's current
    #     step (text nil before its first tool: "working")
    #   {phase: "done", text, at, turn_id, ended_at}: the answer's first
    #     real sentence; ended_at is the turn's last_turn.ended_at, so a
    #     reader shows it only for that turn
    #
    # A waiting line is not written here: the session file's
    # pending_question has the question already. A canceled or failed turn,
    # or one with no answer, removes the file (the reader says the state
    # from last_turn). Written only on a change of phase or text (`at` moves
    # only then), at most once per tool step (a step's parallel calls: its
    # first; each step waits on the model, and chi web's hub reads it at
    # most once a tick). One <1 KB AtomicFile write.
    class NowLine
      FILE = "now.json"
      RUNNING = "running"
      DONE = "done"
      # A line's longest text (characters, the "…" included).
      MAX_CHARS = 100
      # Tools whose title is the whole step (a command's own words).
      TITLE_ONLY = [ToolNames::Execute::NAME, ToolNames::TaskCreate::NAME].freeze

      # @param session_dir [String] the session's folder
      # @return [Hash, nil] the saved line (symbol keys), nil without a
      #   readable one
      def self.read(session_dir)
        data = JSON.parse(File.read(File.join(session_dir, FILE)).force_encoding(Encoding::UTF_8), symbolize_names: true)
        return nil unless data.is_a?(Hash) && [RUNNING, DONE].include?(data[:phase])

        data.slice(:phase, :text, :tool, :at, :turn_id, :ended_at).transform_values { |v| v&.to_s }
      rescue StandardError # degrade-ok: no file or a torn one is no line (the card says the state)
        nil
      end

      # @param session_dir [String] the session's folder
      # @param last_turn [#call] the session's LastTurn now (the Engine sets
      #   it just before the end event), for the done line's ended_at
      # @param clock [#call] Time now
      def initialize(session_dir, last_turn: -> {}, clock: -> { Time.now })
        @path = File.join(session_dir, FILE)
        @last_turn = last_turn
        @clock = clock
        @mutex = Mutex.new
        @shown = nil      # the line on disk (phase, text, turn_id)
        @iteration = nil  # the tool step whose first call is shown
        @turn_id = nil    # the running turn's (its :turn_started)
      end

      def call(event)
        @mutex.synchronize { fold(event) }
      rescue StandardError # degrade-ok: a line is display only; never break the running turn
        nil
      end

      # A Bridge starts or stops: a running line is no one's any more; a
      # done line stays (it is the idle line until the next turn).
      def clear
        @mutex.synchronize do
          @iteration = nil
          saved = self.class.read(File.dirname(@path))
          if saved && saved[:phase] == RUNNING
            FileUtils.rm_f(@path)
            @shown = nil
          end
        end
      rescue StandardError # degrade-ok: a Bridge starting or stopping never fails on its line
        nil
      end

      # Cut +text+ to MAX_CHARS on one line.
      def self.cut(text)
        text = text.to_s.gsub(/\s+/, " ").strip
        return nil if text.empty?

        text.length > MAX_CHARS ? "#{text[0, MAX_CHARS - 1].rstrip}…" : text
      end

      # Lines no sentence is taken from: a heading, a table row, a rule, a
      # quote's marker alone, a bold line alone (a heading in other words).
      SKIP_LINE = /\A(?:\#{1,6}\s|\||[-*_=]{3,}\s*\z|>\s*\z|\*\*[^*]+\*\*:?\z)/
      # A list's or a quote's marker before the words.
      LINE_MARK = /\A(?:[-*+]\s+|\d+[.)]\s+|>\s*)+/
      # A sentence that says nothing of where the work stands.
      EMPTY_SENTENCE = /\A(?:done|ok(?:ay)?|all done|finished|sure|great)[.!]*\z/i

      # The answer's first real sentence (visible text: AnswerText), plain
      # (no markdown marks), cut to MAX_CHARS; nil when it has none.
      # Headings, code blocks, tables, lead-ins ending in ":" and a bare
      # "Done." are skipped.
      def self.sentence(answer)
        fence = false
        AnswerText.visible(answer).each_line do |raw|
          line = raw.strip
          if line.start_with?("```", "~~~")
            fence = !fence
            next
          end
          next if fence || line.empty? || line.match?(SKIP_LINE)

          plain = line.sub(LINE_MARK, "").gsub(/(\*\*|__|`)/, "").gsub(/\[([^\]]*)\]\([^)]*\)/, '\1').strip
          # A lead-in ("Here is what changed:") says nothing yet.
          next if plain.end_with?(":")

          plain.scan(/.*?[.!?](?=\s|\z)|.+\z/) do |found|
            found = found.strip
            next if found.empty? || found.match?(EMPTY_SENTENCE)

            return cut(found)
          end
        end
        nil
      end

      private

      def fold(event)
        case event[:type]
        when :turn_started
          @iteration = nil
          @turn_id = event[:turn_id]&.to_s
          put({ "phase" => RUNNING, "text" => nil, "tool" => nil, "turn_id" => @turn_id })
        when :tool_call_started then step(event)
        when :turn_completed then done(event)
        when :turn_canceled, :turn_failed then remove
        end
      end

      # The step's first call; the others of the same step (its iteration)
      # keep it.
      def step(event)
        # A tool call outside a turn (no :turn_started since the last end) has no line.
        return unless @turn_id
        return if event[:iteration] && event[:iteration] == @iteration

        @iteration = event[:iteration]
        tool = event[:tool].to_s
        put({ "phase" => RUNNING, "text" => self.class.cut(step_text(event, tool)), "tool" => tool, "turn_id" => @turn_id })
      end

      def step_text(event, tool)
        title = event[:title].to_s.strip
        name = event[:label].to_s.strip
        name = tool if name.empty?
        return name if title.empty?

        TITLE_ONLY.include?(tool) ? title : "#{name} #{title}"
      end

      def done(event)
        result = event[:result]
        exhausted = event.dig(:turn_summary, :exhausted) || (result.respond_to?(:exhausted?) && result.exhausted?)
        text = if exhausted
                 nil
               else
                 self.class.sentence(result.respond_to?(:text) ? result.text : event.dig(:turn_summary, :output))
               end
        ended_at = @last_turn.call&.ended_at
        return remove if text.nil? || ended_at.nil?

        put({ "phase" => DONE, "text" => text, "turn_id" => (event[:turn_id] || @turn_id)&.to_s, "ended_at" => ended_at.to_s })
        @turn_id = nil
      end

      # Write +line+ when it says something new; `at` is the write's time.
      def put(line)
        return if @shown && @shown.slice("phase", "text", "turn_id") == line.slice("phase", "text", "turn_id")

        FileUtils.mkdir_p(File.dirname(@path))
        AtomicFile.write(@path, JSON.generate(line.merge("at" => @clock.call.utc.iso8601(3)).compact))
        @shown = line
      end

      def remove
        @iteration = nil
        @turn_id = nil
        return if @shown.nil? && !File.exist?(@path)

        @shown = nil
        FileUtils.rm_f(@path)
      end
    end
  end
end
