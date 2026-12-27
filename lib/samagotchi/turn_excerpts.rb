# frozen_string_literal: true

require "json"
require_relative "session_paths"
require_relative "session_messages"
require_relative "analytics_file"
require_relative "redact"
require_relative "speaker"

module Samagotchi
  # The failing tool calls of given turns, with their error results, cut:
  # a page's reader of session text (Pages::Runtime#turn_excerpts,
  # docs/pages.md; FollowUps, GuardBlocks and SavedTurns are the others). SessionStats picks the turns and keeps no text; this
  # reads only the turns it is given. Read-only, without a lock.
  #
  # A turn's excerpt is its records (analytics.json) whose status is error
  # or blocked, at most MAX_CALLS_PER_TURN, each paired with its call's
  # arguments and its result (the session file's messages), and a failed
  # turn's failure line. The user's prompt and the last assistant text come
  # only with include_text. A participant's turn (Speaker.of) has neither,
  # and no calls: the owner's words only. Every field goes through Redact.text (key
  # shapes, the home as ~) before it is cut, and all of them together stay
  # within max_chars.
  #
  # Pairing is strict: a turn's messages run from the one carrying its id
  # to the next carrying another; each assistant message with tool calls is
  # one iteration. The turn is paired only when its whole record list (every
  # status) has one call per record, in the same order, at the same
  # iteration and position, with names that agree. Anything else (a
  # continue turn, which no message names; a raw-prompt joined response; a
  # shifted numbering) leaves the turn unpaired: its error records by tool
  # and status, with no arguments or result, never a guess.
  module TurnExcerpts
    # About 4k tokens over every String the result holds.
    MAX_CHARS = 14_000
    MAX_CALLS_PER_TURN = 8
    ARGS_CHARS = 200
    RESULT_CHARS = 300
    LINE_CHARS = 300
    CUT = "…"
    FAILING = %w[error blocked].freeze
    MCP_TOOL = "call_tool"
    ASSISTANT_ROLES = %w[assistant model].freeze

    # +excerpts+ in the order asked, +left_out+ the calls the budget
    # dropped, +unpaired+ the turns that couldn't be paired, +unreadable+
    # the session files and analytics.json that didn't read.
    Result = Data.define(:excerpts, :left_out, :unpaired, :unreadable)

    # One turn: +failure+ its failure line (nil unless it failed), +calls+
    # its failing calls, +paired+ false when they couldn't be paired with
    # their messages, +prompt+ / +answer+ nil unless include_text.
    Excerpt = Data.define(:session_id, :turn_id, :started_at, :status, :failure, :calls, :paired, :prompt, :answer)

    # One failing call: +tool+ the record's tool, +target+ a call_tool's
    # <server>/<tool> (else nil), +status+ error or blocked, +args+ and
    # +result+ cut (nil for an unpaired turn's).
    Call = Data.define(:tool, :target, :status, :args, :result)

    # What is known of a call in the messages.
    Said = Data.define(:name, :iteration, :position, :id, :arguments)

    module_function

    # @param turns [Array<Array(String, String)>] [session_id, turn_id]
    #   pairs, worst first
    # @param include_text [Boolean] add each turn's prompt and answer
    # @param max_chars [Integer] the budget over every String returned
    # @return [Result]
    def read(turns, include_text: false, max_chars: MAX_CHARS)
      budget = Budget.new(max_chars)
      unpaired = 0
      sessions = {}
      unreadable = 0
      excerpts = Array(turns).filter_map do |session_id, turn_id|
        # A short or nil pair would find a turn record without an id.
        next unless turn_id.is_a?(String)

        unless sessions.key?(session_id)
          sessions[session_id] = load(session_id)
          unreadable += sessions[session_id].unreadable
        end
        files = sessions[session_id]
        record = files.turn(turn_id)
        next unless record

        excerpt = excerpt_of(session_id, record, files, include_text, budget)
        unpaired += 1 unless excerpt.paired
        excerpt
      end
      Result.new(excerpts: excerpts.freeze, left_out: budget.left_out, unpaired: unpaired, unreadable: unreadable)
    end

    # A session's two files, parsed once a call.
    Files = Data.define(:messages, :turn_records, :tool_records, :unreadable) do
      def turn(id) = turn_records.find { |record| record["id"] == id }

      def records_of(turn_id)
        tool_records.select { |record| record["turn_id"] == turn_id }
                    .sort_by { |record| [record["iteration"].to_i, record["call_index"].to_i] }
      end
    end

    # What's left to spend, and what didn't fit.
    class Budget
      attr_reader :left_out

      def initialize(chars)
        @left = chars
        @left_out = 0
      end

      # Spend +texts+' characters when they fit.
      def take?(*texts)
        size = texts.sum { |text| text.to_s.length }
        return false if size > @left

        @left -= size
        true
      end

      def drop = @left_out += 1
    end

    def load(session_id)
      none = Files.new(messages: [], turn_records: [], tool_records: [], unreadable: 0)
      return none unless SessionPaths.valid_id?(session_id)

      path = SessionPaths.session_file(session_id)
      return none unless File.exist?(path)

      unreadable = 0
      # The file and its messages (wherever it keeps them): either unreadable
      # counts the session as one.
      messages = begin
        SessionMessages.parse(path) { |data| SessionMessages.of_file(data, path: path) if data.is_a?(Hash) }
      rescue JSON::ParserError, SystemCallError
        unreadable += 1
        nil
      end
      dir = SessionPaths.session_dir(session_id)
      analytics = AnalyticsFile.read(dir)
      unreadable += 1 if analytics.nil? && File.exist?(AnalyticsFile.path(dir))
      return none.with(unreadable: unreadable) unless messages && analytics

      Files.new(messages: side(hashes(messages)), turn_records: hashes(analytics["turn_records"]),
                tool_records: hashes(analytics["tool_records"]), unreadable: unreadable)
    end

    def excerpt_of(session_id, record, files, include_text, budget)
      turn_id = record["id"]
      slice = slice_of(files.messages, turn_id)
      records = files.records_of(turn_id)
      pairs = slice && pair(records, slice)
      opening = slice&.find { |m| m["role"] == "user" && m["turn_id"] == turn_id }
      # A participant's turn: no text of theirs (a call's args can carry it).
      # Speaker reads a session's symbol keys: given these string ones it
      # would miss the author, and the text would go out.
      participant = opening && Speaker.of(SessionMessages.symbolize(opening)) == :participant
      failing = participant ? [] : records.select { |r| FAILING.include?(r["status"]) }.first(MAX_CALLS_PER_TURN)

      failure = failure_line(record)
      failure = nil unless budget.take?(failure)
      prompt = answer = nil
      if include_text && slice && !participant
        prompt = take(budget, cut(opening && opening["content"], LINE_CHARS))
        answer = take(budget, cut(last_answer(slice), LINE_CHARS))
      end
      calls = failing.filter_map do |r|
        call = pairs ? paired_call(r, pairs, slice) : Call.new(tool: cut(r["tool"].to_s, ARGS_CHARS), target: nil, status: r["status"], args: nil, result: nil)
        next call if budget.take?(call.tool, call.target, call.status, call.args, call.result)

        budget.drop
        nil
      end
      # A turn with no failing call has nothing to pair.
      Excerpt.new(session_id: session_id, turn_id: turn_id, started_at: record["started_at"], status: record["status"],
                  failure: failure, calls: calls.freeze, paired: failing.empty? || !pairs.nil?, prompt: prompt,
                  answer: answer)
    end

    def take(budget, text) = text && budget.take?(text) ? text : nil

    # The turn's messages: from the one carrying its id to the next carrying
    # another; nil when none carries it (a continue turn).
    def slice_of(messages, turn_id)
      start = messages.index { |m| m["turn_id"] == turn_id }
      return nil unless start

      rest = messages[(start + 1)..].take_while { |m| m["turn_id"].nil? || m["turn_id"] == turn_id }
      [messages[start], *rest]
    end

    # Each record's call (record => Said, by identity), or nil when the turn doesn't pair
    # whole: a joined raw-prompt response, a different count, order,
    # position or name.
    def pair(records, slice)
      return nil if slice.any? { |m| m["role"] == "tool_response" && !m["tool_call_id"] }

      said = []
      iteration = 0
      slice.each do |message|
        next unless ASSISTANT_ROLES.include?(message["role"]) && message["tool_calls"].is_a?(Array) && !message["tool_calls"].empty?

        iteration += 1
        message["tool_calls"].each_with_index do |call, index|
          call = {} unless call.is_a?(Hash)
          function = call["function"].is_a?(Hash) ? call["function"] : {}
          said << Said.new(name: (call["name"] || function["name"]).to_s, iteration: iteration, position: index + 1,
                           id: call["id"], arguments: call["arguments"] || function["arguments"] || call["args"])
        end
      end
      return nil unless said.size == records.size

      matched = records.zip(said)
      return nil unless matched.all? { |record, call| same?(record, call) }

      {}.compare_by_identity.tap { |by_record| matched.each { |record, call| by_record[record] = call } }
    end

    # The record is the call's: the same iteration, position and name (a
    # call_tool's record may carry the MCP tool's name, with a / or via
    # call_tool; an alias's its called_as).
    def same?(record, call)
      return false unless record["iteration"].to_i == call.iteration && record["call_index"].to_i == call.position

      tool = record["tool"].to_s
      return true if [tool, record["called_as"].to_s].include?(call.name)

      call.name == MCP_TOOL && (tool == MCP_TOOL || tool.include?("/") || record["via"] == MCP_TOOL)
    end

    def paired_call(record, pairs, slice)
      said = pairs.fetch(record)
      response = slice.find { |m| m["role"] == "tool_response" && !said.id.nil? && m["tool_call_id"] == said.id }
      Call.new(tool: cut(record["tool"].to_s, ARGS_CHARS), target: cut(target(said), ARGS_CHARS), status: record["status"],
               args: cut(arguments_text(said.arguments), ARGS_CHARS), result: response && cut(response["content"], RESULT_CHARS))
    end

    # A call_tool's <server>/<tool>: its tool argument, else its name;
    # uncut (the caller cuts it like every other field).
    def target(said)
      return nil unless said.name == MCP_TOOL

      args = said.arguments
      args = parse(args) if args.is_a?(String)
      return nil unless args.is_a?(Hash)

      name = [args["tool"], args["name"]].find { |v| v.is_a?(String) && !v.empty? }
      name&.include?("/") ? name : nil
    end

    def parse(text)
      JSON.parse(text)
    rescue JSON::ParserError
      nil
    end

    # Arguments as compact JSON, a String as it is.
    def arguments_text(arguments)
      return nil if arguments.nil?

      arguments.is_a?(String) ? arguments : JSON.generate(arguments)
    rescue JSON::GeneratorError
      arguments.to_s
    end

    def failure_line(record)
      return nil unless record["status"] == "failed"

      failure = record["failure"].is_a?(Hash) ? record["failure"] : {}
      line = [failure["summary"], failure["message"]].find { |v| v.is_a?(String) && !v.strip.empty? }
      cut(line, LINE_CHARS)
    end

    # The turn's last assistant text.
    def last_answer(slice)
      slice.reverse_each do |message|
        next unless ASSISTANT_ROLES.include?(message["role"])

        text = text_of(message["content"])
        return text unless text.strip.empty?
      end
      nil
    end

    def text_of(content)
      case content
      when String then content
      when Array then content.filter_map { |part| part.is_a?(Hash) ? part["text"] : part.is_a?(String) && part }.join(" ")
      else ""
      end
    end

    # Redacted, whitespace runs as one space, at most +chars+ characters
    # (CUT counted in), never inside a character.
    def cut(text, chars)
      text = text_of(text) unless text.nil? || text.is_a?(String)
      return nil if text.nil?

      text = Redact.text(text.scrub, Redact::Viewer.new(cwd: nil)).gsub(/\s+/, " ").strip
      text.length > chars ? "#{text[0, chars - CUT.length]}#{CUT}" : text
    end

    def hashes(value) = value.is_a?(Array) ? value.grep(Hash) : []

    # The file's string-keyed messages with hidden or masked entries as the
    # model reads them (LLMContextView.side, which reads symbol keys): a
    # dropped step's copies are empty and have no calls, so its turn does not
    # pair (no arguments, no result: never a guess).
    def side(messages)
      return messages unless messages.any? { |message| message.key?("edits") }

      # Lazy: a page's runner loads this file alone (pages_runtime_spec.rb).
      require_relative "llm_context_side"
      LLMContextView.side(messages.map { |message| symbolized(message) }).map { |message| message.transform_keys(&:to_s) }
    end

    # Symbol keys, as Session.load gives them (its image refs too).
    def symbolized(message)
      message = message.transform_keys(&:to_sym)
      message[:images] = message[:images].map { |ref| ref.is_a?(Hash) ? ref.transform_keys(&:to_sym) : ref } if message[:images].is_a?(Array)
      message
    end
  end
end
