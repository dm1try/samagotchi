# frozen_string_literal: true

require_relative "../log"

module Samagotchi
  class Bridge
    # Core's never-list (docs/internals/audiences.md, The core stages): the
    # owner-only fields no audience gets, whatever its projector made, taken
    # out of every event, turn item, drawing and seed after the text guard
    # and before the gate. A field is matched by its exact name (a String or
    # a Symbol key) at any depth, never by a part of it: the context's
    # +estimated_used_tokens+ a participant reads is not +total_tokens+. Not
    # +tokens+: a working set file's size in tokens is the participant's
    # (NonOwnerReads.working_set_item). Taking one
    # out is a projector's bug, never the audience's end: the rest goes on,
    # and one log line per field and instance names it (never its value).
    # One per generation (AudiencePipeline), on the instance's thread.
    class AudienceNeverList
      KEYS = Set.new(%w[
        cost cost_usd usd spend
        model models model_id served_model model_segments provider
        input_tokens output_tokens prompt_tokens completion_tokens total_tokens
        cache_read_tokens cache_creation_tokens counts
        thinking reasoning reasoning_content signature
        system_prompt prompt_parts
        arguments args params tool_output output stdout stderr
        payload detail
      ]).freeze

      # @param audience [String] its name, for the log
      def initialize(audience:)
        @audience = audience
        @noted = Set.new
      end

      # +value+ without any owner-only field.
      def strip(value)
        case value
        when Hash
          value.each_with_object({}) do |(key, item), out|
            if KEYS.include?(key.to_s)
              note(key.to_s)
            else
              out[key] = strip(item)
            end
          end
        when Array then value.map { |item| strip(item) }
        else value
        end
      end

      private

      def note(field)
        return unless @noted.add?(field)

        Log.warn(:bridge, "audience_owner_field_stripped", audience: @audience, field: field)
      end
    end
  end
end
