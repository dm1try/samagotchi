# frozen_string_literal: true

require "json"
require "time"
require_relative "analytics_file"
require_relative "answer_tail"
require_relative "answer_text"
require_relative "bridge/card_store"
require_relative "client_id"
require_relative "llm_context_edit"
require_relative "llm_context_side"
require_relative "memory_paths"
require_relative "paths"
require_relative "redact"
require_relative "saved_calls"
require_relative "session"
require_relative "session_messages"
require_relative "session_stats"
require_relative "speaker"

module Samagotchi
  # Your turns and their tool calls over the last days, one session at a time
  # (a page's `runtime.turns`, docs/internals/pages.md). Facts for the caller
  # to judge: what a guard's words mean, or which answer was wrong, is the
  # page's to say. Read-only, without a lock.
  #
  # The facts come from the messages as stored. The texts (a turn's message
  # and answer, a call's arguments and result) come only with include_text,
  # whole, and cleaned when the caller reads them (redacting every text of a
  # big window takes longer than a page may run). Three rules hold for each:
  # - known key shapes go (Redact), an argument's by its name too;
  # - a turn a participant opened, or wrote a line into, has none;
  # - what an edit hides or masks (/edits) has none: a step's arguments and
  #   results, and a message or answer until the edit is applied, then as the
  #   model reads it.
  # What may not be read isn't kept in the values at all, and nothing they
  # print holds a text.
  module SavedTurns
    DAYS = 14
    # Terminal controls and the marks that reorder text on screen.
    CONTROLS = /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/
    # What a tool's or a guard's name looks like: a word or two. A result that
    # imitates a deny may hold any text in the name's place.
    NAME = %r{\A[\w.:@/-]+(?: [\w.:@/-]+)?\z}
    NAME_CHARS = 80
    NO_TOOL_NAME = "(unnamed)"
    # A guard with no name, as SavedCalls.guard_of has it.
    NO_GUARD_NAME = "hook"
    SKILL = /\bskill_[\w-]+/
    NO_BLOCK = "turns takes a block: turns(…) do |session| … end"

    # +project+, +picked_by+, +days+, +since+, +sessions_capped+ and
    # +unreadable+ as SessionStats::Listing has them; +unmatched+ the results
    # whose call couldn't be found, by outcome ({"ok" => 2}).
    Result = Data.define(:project, :picked_by, :days, :since, :sessions_capped, :unreadable, :unmatched)

    # One session: +project+ and +working_directory+ as shown (~ for the
    # home; nil for none), +continues+ the id of the session it goes on from,
    # +card_texts+ how many texts you typed on a question's card in the days
    # (at least: a session keeps its last cards; nil when they don't read).
    Session = Data.define(:id, :project, :continues, :working_directory, :card_texts, :turns)

    # Facts with texts beside them: what a value prints is its facts.
    module Printed
      def to_h = self.class::FACTS.to_h { |name| [name, public_send(name)] }
      def inspect = "#<#{self.class.name.split("::").last} #{to_h.map { |name, value| "#{name}=#{value.inspect}" }.join(" ")}>"
      def to_s = inspect
    end

    # One turn. +by+ is who opened it: "you", "participant" or "other" (a
    # schedule, an agent, a plugin…), nil for what stands before the session's
    # first message; +via_send+ that it came through `chi send`; +counted+
    # that it started in the days asked for (or at no known time) and is no
    # copy of an older session's; +skills+ the skills its message names, of
    # the system memories' own.
    class Turn
      include Printed

      FACTS = %i[id at by via_send counted skills calls].freeze
      attr_reader(*FACTS)

      def initialize(message:, answer:, **facts)
        FACTS.each { |name| instance_variable_set(:"@#{name}", facts.fetch(name)) }
        @message = message
        @answer = answer
      end

      # @return [String, nil] the text it was opened with
      def message = @message&.call

      # @return [String, nil] its last answer
      def answer = @answer&.call
    end

    # One tool call. +step+ is its message's place in the session (the calls
    # of one step share it); +outcome+ "ok", "error", "stopped", "blocked" (a
    # rule or a hook denied it: +guard+ names it), "declined" (you or a parent
    # agent), "unanswered" (an approval or question nobody answered) or
    # "none" (no result found); +alike+ a number the same calls of
    # the session share; +counted+ as its turn's, but for the call itself.
    class Call
      include Printed

      FACTS = %i[tool step outcome guard alike counted started_at ended_at].freeze
      attr_reader(*FACTS)

      def initialize(args:, result:, **facts)
        FACTS.each { |name| instance_variable_set(:"@#{name}", facts.fetch(name)) }
        @args = args
        @result = result
      end

      # @return [Hash, Array, String, nil] its arguments; nil when left out
      def args = @args&.call

      # @return [String, nil] its result; a blocked one's is the guard's reason
      def result = @result&.call
    end

    module_function

    # @param project [String, :all, nil] as SessionStats.window takes it
    # @param days [Integer] whole days before today, which is read too; the
    #   retention may give fewer (Result#days)
    # @param include_text [Boolean] true gives the texts too
    # @yieldparam session [Session] the oldest first
    # @return [Result]
    # @raise [ArgumentError] no block, or days SessionStats.window refuses
    def read(project: nil, days: DAYS, include_text: false, now: Time.now)
      raise ArgumentError, NO_BLOCK unless block_given?

      window = SessionStats.window(project: project, days: days, now: midnight(now))
      shared = Shared.new(since: Time.iso8601(window.since), include_text: include_text, skills: skill_names)
      unreadable = window.unreadable
      # The oldest session first: a fork's copy of a turn comes after it.
      window.summaries.sort_by { |s| [s.created_at.to_s, s.id] }.each do |summary|
        session = begin
          Reading.new(summary, window.roots[summary.id], shared).session
        rescue StandardError # degrade-ok: counted, and its message dropped: a parser's quotes the file
          unreadable += 1
          next
        end
        yield session
      end
      Result.new(project: window.project, picked_by: window.picked_by, days: window.days, since: window.since,
                 sessions_capped: window.capped, unreadable: unreadable, unmatched: shared.unmatched.tally)
    end

    def midnight(now) = now.getlocal.then { |t| Time.new(t.year, t.month, t.day) }

    # The names of the skills among the system memories.
    def skill_names = Dir.glob("skill_*.md", base: MemoryPaths.system_dir).map { |file| file[/\A[^.]+/] }.uniq

    # The owner's own words. Speaker.of alone reads a schedule's, a
    # delegate's and a plugin's opening as the owner's; the sender's id says
    # who it was. An opening with no id (an older chi's) is the owner's in a
    # session a person started. Not theirs either: the page's Restart, and a
    # Verify turn's text, which its button wrote.
    def owner?(message, summary)
      return false if Speaker.of(message) != :owner || message[:verify] || message[:client_id] == ClientId::WEB_RESTART

      id = message[:client_id]
      id.nil? ? SessionStats.person_started?(summary) : ClientId.owner?(id)
    end

    # How many of the session's question cards the owner typed a text on since
    # +since+ (the text itself is not kept).
    def card_texts(id, since)
      path = File.join(Samagotchi::Session.session_dir(id), Bridge::CardStore::FILE)
      return 0 unless File.exist?(path)

      data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      SessionStats.hashes(data.is_a?(Hash) ? data["entries"] : nil).count do |entry|
        question = entry["pending_question"]
        answer = entry["answer"]
        next false unless question.is_a?(Hash) && answer.is_a?(Hash) && answer["by"].nil?

        at = SessionStats.time(question["created_at"])
        at && at >= since && !answer["freeform"].to_s.strip.empty?
      end
    end

    # +text+ on plain lines, with no controls, redacted: the controls first,
    # as one may split a key.
    def clean(text)
      text = text.to_s.scrub.gsub(/\r\n?|[\u0085\u2028\u2029]/, "\n").tr("\t", " ").gsub(CONTROLS, "")
      Redact.text(text, Redact::Viewer.new(cwd: nil))
    end

    # What gives +raw+ cleaned when it is called, once. Made here, so it holds
    # +raw+ alone and not the session it came from.
    def later(raw, cleaner)
      read = nil
      -> { (read ||= [public_send(cleaner, raw)]).first }
    end

    # What the owner saw of an answer; nil when that is nothing.
    def clean_answer(text) = clean(AnswerText.visible(text)).then { |shown| shown unless shown.strip.empty? }

    # +args+ with every text in it cleaned, its keys too, and what stands
    # under a key that names a secret gone whole.
    def clean_args(args)
      case args
      when String then clean(args)
      when Hash then args.to_h { |key, value| [clean(key), secret_name?(key) ? Redact::MARK : clean_args(value)] }
      when Array then args.map { |item| clean_args(item) }
      else args
      end
    end

    # Whether Redact takes the value after +name+ out, in a pair or a header.
    def secret_name?(name) = ["#{name}=x", "#{name}: x"].any? { |pair| clean(pair).end_with?(Redact::MARK) }

    # +name+ when it can be one, else nil.
    def name_only(name)
      name = clean(name)
      name if name.size <= NAME_CHARS && NAME.match?(name)
    end

    # What the sessions of one read share: the settings, the results no call
    # was found for, and the turns and calls met before (as numbers, no text).
    class Shared
      attr_reader :since, :include_text, :skills, :unmatched

      def initialize(since:, include_text:, skills:)
        @since = since
        @include_text = include_text
        @skills = skills
        @unmatched = []
        @met = {}
        @names = {}
      end

      # The session that had +thing+ first, +id+ when none did.
      def first_with(thing, id) = @met[thing.hash] ||= id

      # Whether +thing+ was met before; from now on it is.
      def met?(thing) = @met.key?(thing.hash) || !(@met[thing.hash] = true)

      # +name+ as SavedTurns.name_only has it: the same few names come with
      # every call.
      def name_only(name) = @names.fetch(name) { @names[name] = SavedTurns.name_only(name) }
    end

    # One session's turns.
    class Reading
      def initialize(summary, root, shared)
        @summary = summary
        @root = root
        @shared = shared
        @alike = {}
      end

      def session
        @messages = SessionMessages.restore(SessionStats.hashes(SessionMessages.read(Samagotchi::Session.session_file(@summary.id))))
        @side = LLMContextView.side(@messages)
        openings = @messages.each_index.select { |at| Speaker.turn_opening?(@messages[at]) }
        ends = [*openings, @messages.size]
        turns = openings.zip(ends.drop(1)).map { |first, stop| turn(first, first...stop) }
        Session.new(id: @summary.id, project: folder(@root), continues: SessionStats.word(@summary.continues),
                    working_directory: folder(@summary.working_directory), card_texts: card_texts, turns: [*before(0...ends.first), *turns].freeze)
      end

      private

      def folder(path) = SessionStats.word(path) && SavedTurns.clean(Paths.tilde(path))

      def card_texts
        SavedTurns.card_texts(@summary.id, @shared.since)
      rescue JSON::ParserError, SystemCallError
        nil
      end

      # What stands before the first message, when it holds a call or an answer.
      def before(range)
        turn(nil, range) if range.any? { |step| SessionStats.hashes(@messages[step][:tool_calls]).any? } || answer_in(range)
      end

      # The turn the message at +first+ opens (nil for none), over +range+.
      def turn(first, range)
        opening = first && @messages[first]
        id = opening && SessionStats.word(opening[:turn_id])
        at = opened_at(opening, id)
        recent = at.nil? || SessionStats.time(at) >= @shared.since
        closed = range.any? { |step| Speaker.of(@messages[step]) == :participant }
        message = first && as_read(first)
        answer = answer_in(range)&.then { |step| as_read(step) }
        Turn.new(id: id, at: at, by: opening && sender(opening), via_send: !opening.nil? && opening[:client_id] == ClientId::CLI_SEND,
                 counted: !copied_turn?(opening, id) && recent, skills: message.to_s.scan(SKILL).uniq & @shared.skills,
                 calls: calls(range, id, id || opening&.values_at(:at, :content), recent, closed),
                 message: text(message, closed), answer: text(answer, closed, :clean_answer))
      end

      # +raw+ to be cleaned when it is read; nil when it may not be.
      def text(raw, closed, cleaner = :clean)
        SavedTurns.later(raw, cleaner) unless raw.nil? || closed || !@shared.include_text
      end

      def sender(opening)
        return "you" if SavedTurns.owner?(opening, @summary)

        Speaker.of(opening) == :participant ? "participant" : "other"
      end

      # The message's own time, else its turn record's.
      def opened_at(opening, id) = [opening && opening[:at], id && record_of(id)["started_at"]].find { |at| SessionStats.time(at) }

      # Whether the turn was met before: by its id, else (an older chi's) by
      # its time and words, and then only in another session.
      def copied_turn?(opening, id)
        return @shared.met?([:turn, id]) if id
        return false unless opening && opening[:at]

        @shared.first_with([:turn, *opening.values_at(:at, :content)], @summary.id) != @summary.id
      end

      # The text of the message at +step+ as the model reads it; nil while an
      # edit that hides or masks it waits to be applied.
      def as_read(step)
        LLMContextView.user_text(@side[step]) if !LLMContextEdit.drop_on?(@messages[step]) || applied?(step)
      end

      def applied?(step)
        LLMContextView.hidden?(@side[step]) &&
          LLMContextEdit.on(@messages[step]).each_value.all? { |edit| edit.applied? || !LLMContextEdit::ALWAYS_ON.include?(edit.kind) }
      end

      # The place of the last answer in +range+: never a step's text.
      def answer_in(range)
        range.reverse_each.find { |step| Array(@messages[step][:tool_calls]).empty? && AnswerTail.answer?(@side[step]) }
      end

      def calls(range, turn_id, stamp, recent, closed)
        said = range.flat_map { |step| SavedCalls.at(@messages, step) { |result| @shared.unmatched << outcome(result) } }
        records = records_of(said, turn_id)
        said.each_with_index.map do |call, nth|
          call(call, records[call], closed || hidden?(call.step), recent && !copied_call?(call, stamp, nth))
        end.freeze
      end

      def call(call, record, closed, counted)
        decider, reason = call.result&.match(SavedCalls::DENIED)&.captures
        # The advice after the reason goes: it may quote an earlier result,
        # whose step may be hidden.
        result = reason ? reason.split(Guardrails::Verdict::NOT_ASKED, 2).first.to_s.strip : call.result
        started, ended = (record || {}).values_at("started_at", "completed_at").map { |at| SessionStats.time(at) && at }
        Call.new(tool: @shared.name_only(call.name) || NO_TOOL_NAME, step: call.step, outcome: outcome(call.result, call),
                 guard: decider && guard(decider, record, closed), alike: @alike[call.key.hash] ||= @alike.size + 1,
                 counted: counted, started_at: started, ended_at: ended,
                 args: text(call.args.nil? ? {} : call.args, closed, :clean_args), result: text(result, closed))
      end

      # The guard's name. A result can imitate a deny: where the tool record
      # says the call wasn't blocked, or in a closed turn or step has nothing
      # to say, the name is a text's.
      def guard(decider, record, closed)
        return NO_GUARD_NAME unless record ? record["status"] == "blocked" : !closed

        @shared.name_only(SavedCalls.guard_of(decider)) || NO_GUARD_NAME
      end

      def outcome(result, call = nil)
        return "none" if result.nil?
        return "blocked" if SavedCalls::DENIED.match?(result)
        return "unanswered" if ToolActivity.unanswered?(result, call&.name)
        return "declined" if ToolActivity.guardrail_denied?(result)

        ToolActivity.tool_activity_status(result, call&.name, command: call&.args.is_a?(Hash) ? call.args["command"] : nil)
      end

      # Whether an older session has this call: a fork copies the turn, then
      # goes on in it.
      def copied_call?(call, stamp, nth)
        @shared.first_with([:call, stamp, call.id || nth, call.result], @summary.id) != @summary.id
      end

      # Whether a message of the step holds an edit that hides or masks it.
      def hidden?(step)
        [step, *SavedCalls.replies_to(@messages, step)].any? { |at| LLMContextEdit.drop_on?(@messages[at]) }
      end

      # Each call's tool record: the turn's nth call of a tool is its nth
      # record, when there are as many.
      def records_of(said, turn_id)
        records = tool_records.fetch(turn_id, []).group_by { |record| record["tool"] }
        said.group_by(&:name).each_with_object({}.compare_by_identity) do |(tool, calls), found|
          mine = records.fetch(tool, [])
          calls.zip(mine) { |call, record| found[call] = record } if mine.size == calls.size
        end
      end

      def analytics = @analytics ||= AnalyticsFile.read(Samagotchi::Session.session_dir(@summary.id)) || {}

      def tool_records
        @tool_records ||= SessionStats.hashes(analytics["tool_records"]).select { |record| record["turn_id"] }
                                      .sort_by { |record| [record["iteration"].to_i, record["call_index"].to_i] }.group_by { |record| record["turn_id"] }
      end

      def record_of(turn_id)
        @turn_records ||= SessionStats.hashes(analytics["turn_records"]).to_h { |record| [record["id"], record] }
        @turn_records.fetch(turn_id, {})
      end
    end
    private_constant :Shared, :Reading
  end
end
