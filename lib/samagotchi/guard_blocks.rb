# frozen_string_literal: true

require "json"
require_relative "analytics_file"
require_relative "follow_ups"
require_relative "guardrails/verdict"
require_relative "llm_context_edit"
require_relative "llm_context_side"
require_relative "session"
require_relative "session_messages"
require_relative "session_stats"
require_relative "speaker"
require_relative "tool_activity"
require_relative "tool_names"
require_relative "tool_response"

module Samagotchi
  # The calls a guard blocked over the last days, and what the model did next
  # (a page's `runtime.guard_blocks`, docs/pages.md). A guard is a rule or a
  # hook that denied a call by itself: a call you or a parent agent declined
  # is not one. Read from the results the sessions keep: nothing is recorded
  # for it. Read-only, without a lock.
  #
  # It returns facts, never a verdict: which blocks look wrong is the page's
  # to say. The facts are read from the messages as stored, not as the model
  # reads them (LLMContextView.side empties a dropped repeat, which is what
  # the repeats count). They hold no text of a session. Texts come only
  # with include_text, redacted and then cut, and never for a participant's
  # turn, nor when the block's step or the next one holds a hidden or masked
  # message.
  module GuardBlocks
    DAYS = 14
    TEXT_CHARS = 300
    CUT = "…"

    # What the model did after the block, in the same turn: the same call
    # again, the same tool with other arguments, another tool, or nothing.
    NEXT = %w[same changed other ended].freeze

    # A deny's saved text, after its "[tool]" lead (Verdict#deny_text): who
    # denied it, and the rest.
    DENIED = /\AError: #{Regexp.escape(Guardrails::Verdict::DENIED)} \((.*?)\): (.*)\z/m
    # A near miss's reason: the word that was blocked and the name it was
    # taken for.
    NEAR_MISS = /\A"(.*?)" in the .*? away from the known name "(.*?)"/m

    READS = [ToolNames::Read::NAME, ToolNames::MemoryRead::NAME].freeze
    FILE_WRITES = [ToolNames::Write::NAME, ToolNames::Edit::NAME].freeze
    WRITES = [*FILE_WRITES, ToolNames::MemoryWrite::NAME].freeze
    FILE_TOOLS = [ToolNames::Read::NAME, *FILE_WRITES].freeze

    # One block. +at+ is when its turn opened (ISO 8601; nil when nothing
    # says), +guard+ the bundle's name ("your rules" for config.yml's, "chi"
    # for its own, "hook" for one without a name), +next_step+ one of NEXT.
    # The facts, nil where they don't apply:
    # - +repeats+: the turn's earlier calls with the same arguments that got
    #   a result; +written_between+: whether, after the last of them, a file
    #   was written that could change it (a read: that file; execute: any);
    # - +word_seen+: whether the blocked word of a near miss stands as a whole
    #   word in an earlier result; +same_letters+: whether it is the known
    #   name but for case and punctuation;
    # - +task_seconds+: how long the turn's next task ran, to the end of the
    #   wait for it.
    # +reason+ (without its advice to the model), +call+ and +next_call+ are
    # text (the module comment).
    Block = Data.define(:session_id, :at, :guard, :tool, :next_step, :repeats, :written_between, :word_seen,
                        :same_letters, :task_seconds, :reason, :call, :next_call)

    # +blocks+ oldest first (the undated ones before them); +unpaired+ the
    # blocks whose result couldn't be matched to its call, so not in
    # +blocks+; the rest as SessionStats::Listing has them.
    Result = Data.define(:blocks, :unpaired, :project, :picked_by, :days, :since, :sessions_capped, :unreadable)

    # One saved call: +step+ its message's place in the conversation, +result+
    # its own text without the "[tool]" lead (nil: none, or not matched).
    Call = Data.define(:step, :id, :name, :args, :result, :turn) do
      def denied? = DENIED.match?(result.to_s)
      def ran? = !result.nil? && !denied?
      def worked? = ran? && !result.start_with?("Error")

      # What makes two calls the same: execute's description is only a label.
      def key
        kept = args.is_a?(Hash) && name == ToolNames::Execute::NAME ? args.except("description") : args
        [name, GuardBlocks.squeezed(kept)]
      end
    end

    # A turn: its opening message (nil before the first one) and its place.
    Turn = Data.define(:opening, :index) do
      def id = opening && opening[:turn_id]
      def participant? = Speaker.of(opening) == :participant
      def stamp = id || opening&.values_at(:at, :content)
    end

    module_function

    # @param project [String, :all, nil] as SessionStats.window takes it
    # @param days [Integer] 1 to 366; the retention may give fewer
    # @param include_text [Boolean] true adds each block's texts
    # @return [Result]
    # @raise [ArgumentError] days SessionStats.window refuses
    def read(project: nil, days: DAYS, include_text: false, now: Time.now)
      window = SessionStats.window(project: project, days: days, now: now)
      since = Time.iso8601(window.since)
      counts = Hash.new(0)
      seen = {}
      # The oldest session first: a fork's copy of a block comes after it.
      blocks = window.summaries.sort_by { |s| [s.created_at.to_s, s.id] }.flat_map do |summary|
        Reading.new(summary, since: since, include_text: include_text, seen: seen, counts: counts).blocks
      rescue StandardError
        # Counted, and its message dropped: a parser's quotes the file, and
        # chi keeps a failed page's error.
        counts[:unreadable] += 1
        []
      end
      # A turn's blocks have one time: their order in the session stays.
      blocks = blocks.each_with_index.sort_by { |b, index| [SessionStats.time(b.at).to_f, index] }.map(&:first)
      Result.new(blocks: blocks.freeze, unpaired: counts[:unpaired], project: window.project, picked_by: window.picked_by,
                 days: window.days, since: window.since, sessions_capped: window.capped,
                 unreadable: window.unreadable + counts[:unreadable])
    end

    # The guard a deny names: the last part of "rule X, SOURCE" or "hook X,
    # bundle Y" (a rule's id may hold a comma).
    def guard_of(decider)
      case name = decider.split(",").last.to_s.strip
      when "config" then "your rules"
      when "core" then "chi"
      when "", /\Arule / then "hook"
      else name.delete_prefix("bundle ")
      end
    end

    # +value+ with its texts' whitespace collapsed and its keys sorted.
    def squeezed(value)
      case value
      when String then value.gsub(/\s+/, " ").strip
      when Hash then value.to_h { |key, item| [key.to_s, squeezed(item)] }.sort.to_h
      when Array then value.map { |item| squeezed(item) }
      else value
      end
    end

    # One session's blocks.
    class Reading
      def initialize(summary, since:, include_text:, seen:, counts:)
        @summary = summary
        @since = since
        @include_text = include_text
        @seen = seen
        @counts = counts
      end

      def blocks
        raw = SessionStats.hashes(SessionMessages.read(Session.session_file(@summary.id)))
        # Most sessions hold none: the rest is only for one that does.
        return [] unless raw.any? { |message| deny_in?(message) }

        @messages = SessionMessages.restore(raw)
        @calls = calls
        @calls.each_index.select { |index| @calls[index].denied? }.filter_map { |index| block(index) }
      end

      private

      def deny_in?(message)
        message["role"] == "tool_response" && LLMContextView.user_text({ content: message["content"] }).include?(Guardrails::Verdict::DENIED)
      end

      # Every call of the conversation with its result, in order.
      def calls
        turn = Turn.new(opening: nil, index: 0)
        @messages.each_with_index.flat_map do |message, step|
          turn = Turn.new(opening: message, index: turn.index + 1) if Speaker.turn_opening?(message)
          said = SessionStats.hashes(message[:tool_calls])
          next [] if said.empty?

          said.zip(results(said, step)).map do |call, result|
            Call.new(step: step, id: call[:id], name: name_of(call), args: args_of(call), result: result, turn: turn)
          end
        end
      end

      def function_of(call) = call[:function].is_a?(Hash) ? call[:function] : {}
      def name_of(call) = (call[:name] || function_of(call)["name"]).to_s

      def args_of(call)
        args = call[:arguments] || function_of(call)["arguments"] || call[:args]
        args.is_a?(String) ? JSON.parse(args) : args
      rescue JSON::ParserError
        args
      end

      # The results of the calls +said+ in the message at +step+, in their
      # order: by id, else a joined entry's parts, when there are as many.
      def results(said, step)
        replies = replies_to(step).map { |at| @messages[at] }
        if replies.any? { |reply| reply[:tool_call_id] }
          return said.map { |call| text_of(replies.find { |reply| !call[:id].nil? && reply[:tool_call_id] == call[:id] }) }
        end

        text = replies.map { |reply| LLMContextView.user_text(reply) }.join(ToolResponse::SEPARATOR)
        parts = said.size == 1 ? [text] : parts_of(text)
        return parts.map { |part| ToolActivity.saved_result_text(part) } if replies.any? && parts.size == said.size

        @counts[:unpaired] += parts.count { |part| DENIED.match?(ToolActivity.saved_result_text(part)) }
        said.map { nil }
      end

      # The places of the results that follow the message at +step+.
      def replies_to(step)
        ((step + 1)...@messages.size).take_while { |at| @messages[at][:role] == "tool_response" }
      end

      def text_of(reply) = reply && ToolActivity.saved_result_text(LLMContextView.user_text(reply))

      # A joined entry's results. ToolResponse.split would leave one that
      # opens with a "ran as:" line inside the result before it.
      def parts_of(text)
        text.split(ToolResponse::SEPARATOR, -1).each_with_object([]) do |part, parts|
          next parts << part if parts.empty? || ToolActivity::SAVED_LEAD.match?(part)

          parts[-1] = "#{parts.last}#{ToolResponse::SEPARATOR}#{part}"
        end
      end

      def block(index)
        call = @calls[index]
        decider, reason = call.result.match(DENIED).captures
        at = opened_at(call.turn)
        return if at && SessionStats.time(at) < @since
        return if copied?(call, index, reason)

        following = next_call(index)
        Block.new(session_id: @summary.id, at: at, guard: GuardBlocks.guard_of(decider), tool: call.name, next_step: next_step(call, following),
                  **repeat_facts(index), **name_facts(index, reason),
                  task_seconds: task_seconds(index), **texts(call, following, reason))
      end

      # The message's own time, else its turn record's.
      def opened_at(turn)
        [turn.opening && turn.opening[:at], turn.id && record_of(turn.id)["started_at"]].find { |at| SessionStats.time(at) }
      end

      # Whether an older session has this block: a fork copies the turn.
      def copied?(call, index, reason)
        nth = @calls[0...index].count { |other| other.turn == call.turn }
        key = [call.turn.stamp, call.id || nth, reason]
        (@seen[key] ||= @summary.id) != @summary.id
      end

      # In the next step of the turn, the same tool's call, else the first.
      # A line you type into a running turn doesn't end it.
      def next_call(index)
        call = @calls[index]
        later = @calls.drop(index + 1).select { |other| other.step > call.step && other.turn == call.turn }
        step = later.take_while { |other| other.step == later.first.step }
        step.find { |other| other.name == call.name } || step.first
      end

      def next_step(call, following)
        return "ended" if following.nil?
        return "same" if following.key == call.key

        following.name == call.name ? "changed" : "other"
      end

      def repeat_facts(index)
        call = @calls[index]
        same = (0...index).select { |at| @calls[at].turn == call.turn && @calls[at].ran? && @calls[at].key == call.key }
        { repeats: same.size, written_between: same.empty? ? nil : written?(call, @calls[(same.last + 1)...index]) }
      end

      def written?(call, between)
        between = between.select(&:worked?)
        if call.name == ToolNames::Execute::NAME then between.any? { |other| WRITES.include?(other.name) }
        elsif READS.include?(call.name) then between.any? { |other| WRITES.include?(other.name) && same_file?(call, other) }
        end
      end

      # Two file tools by path. A memory by its name, which is its file's too.
      def same_file?(call, other)
        paths = [call, other].map { |one| one.args.is_a?(Hash) ? (one.args["path"] || one.args["name"]).to_s : "" }
        return false if paths.any?(&:empty?)

        files = [call, other].all? { |one| FILE_TOOLS.include?(one.name) }
        paths.map { |path| files ? File.expand_path(path, @summary.working_directory || "/") : File.basename(path, ".md") }.uniq.one?
      end

      def name_facts(index, reason)
        word, name = reason.match(NEAR_MISS)&.captures
        return { word_seen: nil, same_letters: nil } unless word

        whole = /(?<![[:alnum:]])#{Regexp.escape(word)}(?![[:alnum:]])/
        { word_seen: @calls[0...index].any? { |call| call.ran? && whole.match?(call.result) },
          same_letters: [word, name].map { |text| text.downcase.gsub(/[^[:alnum:]]/, "") }.uniq.one? }
      end

      # From the created_at of the turn's next task to the end of the wait
      # that saw it finish; nil when either is missing.
      def task_seconds(index)
        later = @calls.drop(index + 1)
        task = later.find { |call| call.name == ToolNames::TaskCreate::NAME && call.turn == @calls[index].turn }
        id = task&.result.to_s[/^task_id: (\S+)/, 1]
        started = SessionStats.time(task&.result.to_s[/^created_at: (\S+)/, 1])
        wait = id && later.find do |call|
          call.name == ToolNames::TaskWait::NAME && call.result.to_s.start_with?("task_id: #{id}\nstatus: completed\n")
        end
        ended = wait && ended_at(wait)
        started && ended ? (ended - started).round : nil
      end

      # When a call returned, by its tool record: the turn's nth of that tool.
      def ended_at(call)
        records = SessionStats.hashes(analytics["tool_records"]).select { |r| r["turn_id"] == call.turn.id && r["tool"] == call.name }
        calls = @calls.select { |other| other.turn == call.turn && other.name == call.name }
        return unless call.turn.id && records.size == calls.size

        ordered = records.sort_by { |r| [r["iteration"].to_i, r["call_index"].to_i] }
        SessionStats.time(ordered[calls.index { |other| other.equal?(call) }]["completed_at"])
      end

      def analytics = @analytics ||= AnalyticsFile.read(Session.session_dir(@summary.id)) || {}

      def record_of(turn_id)
        SessionStats.hashes(analytics["turn_records"]).find { |record| record["id"] == turn_id } || {}
      end

      def texts(call, following, reason)
        return { reason: nil, call: nil, next_call: nil } unless @include_text && !call.turn.participant? && !hidden?(call, following)

        # The advice after the reason goes: it may quote an earlier
        # result, whose step may be hidden.
        { reason: cut(reason.split(Guardrails::Verdict::NOT_ASKED, 2).first.to_s), call: cut(args_text(call)),
          next_call: following && cut("#{following.name} #{args_text(following)}") }
      end

      # Whether a message of either step is hidden or masked (/edits).
      def hidden?(*calls)
        calls.compact.flat_map { |call| [call.step, *replies_to(call.step)] }.any? { |at| LLMContextEdit.drop_on?(@messages[at]) }
      end

      def args_text(call)
        return call.args.to_s unless call.args.is_a?(Hash)

        call.args.map { |key, value| "#{key}=#{value.is_a?(String) ? value : JSON.generate(value)}" }.join(" ")
      end

      # On one line, redacted before the cut: half a key looks like none.
      def cut(text)
        text = FollowUps.clean(text).gsub(/\s+/, " ").strip
        text.size > TEXT_CHARS ? "#{text[0, TEXT_CHARS - CUT.size]}#{CUT}" : text
      end
    end
  end
end
