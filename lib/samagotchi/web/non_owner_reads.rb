# frozen_string_literal: true

require_relative "../output_formatter"
require_relative "../model_markup"
require_relative "../redact"
require_relative "../file_ref"
require_relative "../verify_anchor"
require_relative "key_guard"

module Samagotchi
  module Web
    # The whole values chi web hands a non-owner (a participant) outside
    # their audience's stream and snapshot: the show's timing (#timing) and
    # verdicts (#verdicts), GET …/working_set (#working_set) and a wait's
    # reply (#reply). Each is an allowlist that builds a new hash from named
    # fields, every string through Redact. Core: chi web serves these with
    # no audience code loaded. The audience's projection
    # (Web::ParticipantView, the worker's) reads some of them too (a
    # verdict, the working set, a model message's visible raw text, a
    # project path). Pure: no I/O; keys of what comes in may be strings
    # (JSON) or symbols. See docs/internals/participants.md (What a
    # participant sees).
    module NonOwnerReads
      # A turn record's fields a participant reads: its id and times (the
      # turn time) and its speed. Never its cost, tokens, model, author,
      # cancel reason or failure.
      TURN_RECORD_KEYS = %w[id started_at completed_at duration_ms decode_tps tps_source].freeze
      # The running turn's (SessionMetrics#active_turn_snapshot).
      ACTIVE_TURN_KEYS = %w[id started_at duration_ms].freeze

      # The working set's states and ops a participant's item may carry
      # (WorkingSet::Item).
      WORKING_SET_STATES = %w[live stale forgotten dropped].freeze
      WORKING_SET_OPS = %w[read edit].freeze

      # Markup a reply may hold whole (closed): kept for the tool rows read
      # from it (MessageParts) and stripped by the display.
      CLOSED_BLOCKS = Regexp.union(OutputFormatter::QWEN_THINK_RE, OutputFormatter::QWEN_TOOL_CALL_RE,
                                   OutputFormatter::GEMMA_TOOL_CALL_RE, OutputFormatter::GEMMA_THOUGHT_RE)
      # A close with no open before it: what came before was thinking (the
      # raw loop saves prefill + response).
      BARE_CLOSES = [ModelMarkup::THINK_CLOSE, "<channel|>"].freeze
      # An open with no close after it (a cut-off thought, a tool call the
      # loop recovered): everything from it on is the model's own.
      OPENS = [ModelMarkup::THINK_OPEN, ModelMarkup::TOOL_CALL_OPEN, "<|tool_call>", "<|channel>",
               "<|tool_response>", ModelMarkup::TOOL_RESPONSE_OPEN, "<|think|>"].freeze

      module_function

      # The show's timing (SessionShow#timing_from) as a participant may
      # read it: the session's clock, each turn's duration and speed, the
      # running turn's start, and the context's fill (its token counts).
      # Never tool_records (guardrail judgment ids, System 1 labels),
      # active_tools, tokens, model_segments (cost per model), memory_index
      # (memory names) or side (side requests' cost).
      def timing(payload)
        return nil unless payload.is_a?(Hash)

        records = Array(field(payload, :turn_records)).filter_map { |record| pick(record, TURN_RECORD_KEYS) }
        context = field(payload, :context)
        {
          "started_at" => string_or_nil(field(payload, :started_at)),
          "last_activity_at" => string_or_nil(field(payload, :last_activity_at)),
          "session_duration_ms" => number_or_nil(field(payload, :session_duration_ms)),
          "turn_records" => records,
          "tool_records" => [],
          "turn_count" => number_or_nil(field(payload, :turn_count)),
          "active_turn" => pick(field(payload, :active_turn), ACTIVE_TURN_KEYS),
          "active_tools" => [],
          "context" => pick(context, %w[used_tokens window_tokens]),
          "tokens" => nil,
          "model_segments" => [],
          "memory_index" => nil,
          "side" => nil
        }
      end

      def verdicts(records, viewer)
        Array(records).filter_map { |record| verdict_record(record, viewer) }
      end

      def verdict_record(raw, viewer)
        return unless raw.is_a?(Hash)

        anchor = VerifyAnchor.from(field(raw, :anchor))
        verdict = field(raw, :verdict).to_s
        reason = field(raw, :reason)
        check_turn_id = field(raw, :check_turn_id)
        by = field(raw, :by)
        return unless anchor && %w[confirmed refuted unclear].include?(verdict) && reason.is_a?(String)
        return unless check_turn_id.is_a?(String) && !check_turn_id.empty?
        return unless by.nil? || by.is_a?(String)

        out = {
          "anchor" => { "turn_id" => anchor.turn_id, "quote" => anchor.quote },
          "verdict" => verdict, "reason" => reason, "by" => by,
          "check_turn_id" => check_turn_id
        }
        # A Verify fresh verdict: which verdict it checked again (never the
        # child's id: a participant can't open that session).
        of = field(raw, :of)
        out.merge!("fresh" => true, "of" => of) if field(raw, :fresh) == true && of.is_a?(String) && !of.empty?
        Redact.deep(out, viewer)
      end

      # A working set (WorkingSet::Snapshot#to_h: the event's and GET
      # …/working_set's) as a participant may read it: the file items inside
      # the project, each key made project-relative, with its state, tokens,
      # ops, count and pinned; +at+ (the page keeps the newer). Never a
      # memory or URL item, a path outside the project, +first_id+,
      # +has_drop+ or the pending +adds+.
      def working_set(set, viewer)
        items = Array(field(set, :items)).filter_map { |item| working_set_item(item, viewer) }
        at = field(set, :at)
        { "items" => items, **(at.is_a?(Integer) ? { "at" => at } : {}) }
      end

      def working_set_item(item, viewer)
        return nil unless item.is_a?(Hash) && field(item, :kind).to_s == FileRef::KIND

        key = project_path(field(item, :key), viewer.cwd, home: viewer.home) or return nil
        state = field(item, :state).to_s
        out = { "kind" => FileRef::KIND, "key" => key, "state" => WORKING_SET_STATES.include?(state) ? state : "live",
                "ops" => Array(field(item, :ops)).map(&:to_s).select { |op| WORKING_SET_OPS.include?(op) }.uniq,
                "pinned" => field(item, :pinned) == true }
        %i[tokens count].each do |name|
          value = field(item, name)
          out[name.to_s] = value if value.is_a?(Integer) && value >= 0
        end
        out
      end

      # A saved model message's raw content as a participant may read it:
      # closed blocks kept (the display strips them, its tool rows come from
      # them), anything before a bare close and from an unclosed open on
      # dropped, which the display's strip would only untag (leaving the
      # thinking or the tool call's arguments as text).
      def visible_raw(text)
        held = []
        out = text.to_s.gsub(CLOSED_BLOCKS) do |block|
          held << block
          "\u0000#{held.size - 1}\u0000"
        end
        close = BARE_CLOSES.filter_map { |marker| (at = out.rindex(marker)) && (at + marker.size) }.max
        out = out[close..] if close
        cut = OPENS.filter_map { |marker| out.index(marker) }.min
        out = out[0, cut] if cut
        out.gsub(/\u0000(\d+)\u0000/) { held[Regexp.last_match(1).to_i] }
      end

      # A turn's saved reply (the reply file a wait reads) as a participant
      # may read it: no cut-off or closed thinking or tool call, redacted.
      def reply(text, viewer)
        # An END line with no BEGIN before it means the block opened in a text
        # this read never saw (a reply split across messages or steps, so only
        # its second half is here): withhold that head, fail closed. A block
        # whole in the text is left to Redact.
        Redact.text(KeyGuard.withhold_orphan_heads(OutputFormatter.strip_markup(visible_raw(text))), viewer)
      end

      # +path+ relative to +cwd+ when it is inside it, else nil. None when
      # the session's folder is the home folder or / (everything would be
      # "inside": chi's own state and config, other projects).
      def project_path(path, cwd, home: nil)
        return nil unless path.is_a?(String) && cwd.is_a?(String) && !cwd.empty?

        root = File.expand_path(cwd)
        return nil if root == "/" || (home && root == File.expand_path(home.to_s))

        full = File.expand_path(path, root)
        return nil unless full.start_with?("#{root}/")

        full.delete_prefix("#{root}/")
      rescue ArgumentError
        nil
      end

      # +keys+ of +hash+ whose values are plain (a string or a number), nil
      # for a hash with none.
      def pick(hash, keys)
        return nil unless hash.is_a?(Hash)

        out = keys.each_with_object({}) do |key, kept|
          value = field(hash, key.to_sym)
          kept[key] = value if value.is_a?(String) || (value.is_a?(Numeric) && value.to_f.finite?)
        end
        out.empty? ? nil : out
      end

      def string_or_nil(value) = value.is_a?(String) ? value : nil

      def number_or_nil(value) = value.is_a?(Numeric) && value.to_f.finite? ? value : nil

      # +key+ of +hash+ (a Symbol), as a symbol or a string key; nil for a
      # non-Hash.
      def field(hash, key)
        return nil unless hash.is_a?(Hash)

        hash.key?(key) ? hash[key] : hash[key.to_s]
      end
    end
  end
end
