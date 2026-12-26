# frozen_string_literal: true

require_relative "../token_usage"

module Samagotchi
  module LLM
    # A response's token counts, with zeros when no server counts (:none).
    # +completion_tokens+ is 0 when not reported; +out+ is nil then.
    # +cached_tokens+ is the prompt the server reused from its cache,
    # +cache_write_tokens+ what it wrote to it (OpenRouter reports those for
    # Anthropic models); 0 when not reported. +reasoning_tokens+ is the
    # completion's reasoning part (0 when not reported), +cost+ the provider's
    # reported cost in USD (OpenRouter's usage.cost; nil when not reported, a
    # reported 0 stays 0).
    Usage = Data.define(:prompt_tokens, :completion_tokens, :source, :cached_tokens, :cache_write_tokens,
                        :reasoning_tokens, :cost, :draft_n, :draft_accepted, :reported_completion_tokens) do
      # @return [Usage, nil] nil when the payload carries no counts
      def self.from_payload(payload)
        counts = TokenUsage.from_payload(payload)
        return nil unless counts

        new(prompt_tokens: counts.prompt_tokens.to_i, completion_tokens: counts.completion_tokens.to_i,
            source: :server, cached_tokens: counts.cached_tokens.to_i,
            cache_write_tokens: counts.cache_write_tokens.to_i, reasoning_tokens: counts.reasoning_tokens.to_i,
            cost: counts.cost, draft_n: counts.draft_n, draft_accepted: counts.draft_accepted,
            reported_completion_tokens: counts.reported_completion_tokens)
      end

      def self.none = new(prompt_tokens: 0, completion_tokens: 0, source: :none)

      def initialize(prompt_tokens:, completion_tokens:, source:, cached_tokens: 0, cache_write_tokens: 0,
                     reasoning_tokens: 0, cost: nil, draft_n: nil, draft_accepted: nil,
                     reported_completion_tokens: completion_tokens)
        super
      end

      def total_tokens = prompt_tokens + completion_tokens

      # Written tokens only when the server reported them; no counts means nil.
      def out = source == :server ? reported_completion_tokens : nil

      def draft_fields
        return {} unless source == :server

        { draft_n: draft_n, draft_accepted: draft_accepted }.compact
      end

      # The request's prompt-cache counts for a :generation_completed event
      # and the log ({} when the server reported none).
      def cache_fields
        return {} unless source == :server

        TokenUsage.cache_fields(prompt: prompt_tokens, cached: cached_tokens, cache_write: cache_write_tokens)
      end
    end
  end
end
