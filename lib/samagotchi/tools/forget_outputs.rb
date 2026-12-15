# frozen_string_literal: true

require "json"
require_relative "../tool_names"

module Samagotchi
  module Tools
    # forget_outputs, the forget layer's tool (LLMContextStrategy :forget):
    # the model forgets its own tool outputs by id, whole steps and its old
    # answers, with a note that keeps what it learned, or restores what it
    # forgot; list: answers a list of its context (LLMContextListing). Its
    # schema is ToolDeclarations.forget_outputs_schema; the work is
    # LLMContextForget's, on the running turn's conversation
    # (KernelLoop#forget_outputs, through the handler's kctx). This reads
    # the call: models write lists as JSON, as a JSON string, or as words,
    # so every id form is taken.
    class ForgetOutputs
      NAME = ToolNames::ForgetOutputs::NAME

      def self.name = NAME

      # A call, read: the output ids to forget (+ids+), the steps
      # ("step:t52", named by one of their outputs' ids), the old answers
      # and other whole entries ("#31:9c1e", LLMContextRefs), the note, the
      # lines to keep ({id => [[first, last], …]}), the refs to restore (an
      # output's id, a step, an entry or a batch id "b3f9a"), the list asked
      # for (nil: none; :all; a turn's number) and dry_run (answer without
      # saving).
      Request = Data.define(:ids, :note, :keep, :restore, :steps, :entries, :list, :dry_run) do
        def initialize(steps: [], entries: [], list: nil, dry_run: false, **fields) = super

        def restore? = !restore.empty?

        # Whether the call names anything to forget.
        def forget? = !(ids.empty? && steps.empty? && entries.empty?)
      end

      ID = /#?\b(t\d+)\b/
      RANGE = /#?\b(t\d+)\s*[:=]\s*(?:lines?\s*)?(\d+)\s*(?:[-–]\s*(\d+))?/
      # One ref of any kind, in the order the call names them: a step
      # ("step:t52"), a whole entry ("#31:9c1e", the # may be left out), a
      # batch ("b3f9a"), an output ("t41", "#t41").
      REF = /\bstep:\s*#?(t\d+)\b|#?\b(\d+:[0-9a-f]{4})\b|\b(b[0-9a-f]{4})\b|#?\b(t\d+)\b/
      STEP_PREFIX = "step:"
      TRUE_WORDS = %w[true yes 1].freeze

      # @param call [Hash] the internal call (BuiltinCalls: ids:, note: as
      #   content:, keep:, restore:, steps:, list:, dry_run:)
      # @return [Request]
      def self.parse(call)
        keep = ranges(call[:keep])
        named = refs(call[:ids])
        # steps: takes "step:t52" or the bare id of one of its outputs; an
        # entry or batch ref named there stays, to be refused in words
        # (LLMContextForget.plan).
        steps = named.select { |ref| ref.start_with?(STEP_PREFIX) } +
                refs(call[:steps]).map { |ref| ref.match?(/\At\d+\z/) ? step_ref(ref) : ref }
        Request.new(ids: (named.grep(/\At\d+\z/) + keep.keys).uniq,
                    note: (call[:note] || call[:content]).to_s.strip, keep: keep, restore: refs(call[:restore]),
                    steps: steps.uniq,
                    entries: named.select { |ref| ref.start_with?("#") }, list: list(call[:list]),
                    dry_run: truthy?(call[:dry_run]))
      end

      # The ids in +raw+: "t41", "#t41", a list, a JSON list, or words.
      def self.ids(raw)
        text(raw).scan(ID).flatten.uniq
      end

      # The refs in +raw+, each in its own form: "step:t52", "#31:9c1e",
      # "b3f9a", "t41".
      def self.refs(raw)
        text(raw).scan(REF).map do |step, entry, batch, id|
          if step then step_ref(step)
          elsif entry then "##{entry}"
          else batch || id
          end
        end.uniq
      end

      def self.step_ref(id) = "#{STEP_PREFIX}#{id}"

      # nil (no list), :all, or a turn's number ("turn:7", "turn 7", 7).
      def self.list(raw)
        return nil if raw.nil? || raw == false

        words = text(raw).strip.downcase
        return nil if words.empty? || %w[false no].include?(words)

        turn = words[/\A(?:turn\s*[:=]?\s*)?(\d+)\z/, 1]
        turn ? Integer(turn, 10) : :all
      end

      def self.truthy?(raw) = raw == true || TRUE_WORDS.include?(raw.to_s.strip.downcase)

      # "t42:12-40" (or "t42: lines 12-40", "t42=7") entries, by id.
      def self.ranges(raw)
        text(raw).scan(RANGE).each_with_object({}) do |(id, first, last), keep|
          first = first.to_i
          last = last ? last.to_i : first
          (keep[id] ||= []) << [first, last] if first.positive? && last >= first
        end
      end

      def self.text(raw)
        case raw
        when nil then ""
        when Array then raw.map { |item| text(item) }.join(" ")
        when Hash then raw.map { |key, value| "#{key}:#{text(value)}" }.join(" ")
        else raw.to_s
        end
      end
      private_class_method :text
    end
  end
end
