# frozen_string_literal: true

require_relative "level_setting_command"
require_relative "thinking"

module Samagotchi
  # /thinking, the session's own thinking level (Session#thinking):
  # `/thinking off|low|medium|high` sets it, `/thinking default` unsets it
  # (the session follows the process default, the model, its host, then
  # thinking.level). What a change costs the prompt cache:
  # Thinking.cache_cost. See LevelSettingCommand.
  class ThinkingCommand < LevelSettingCommand
    NAME = "/thinking"
    SETTABLE = (Thinking::LEVELS - [Thinking::DEFAULT]).freeze
    USAGE = "usage: #{NAME} [#{Thinking::LEVELS.join("|")}]".freeze

    COST_NOTES = {
      full: "On this model the whole prompt is read again (Gemma's <|think|> starts it).",
      provider: "The request's thinking fields change: a hosted API (OpenRouter, Claude, OpenAI) reads the whole " \
                "conversation again.",
      tail: "Only the prompt's tail changes: the cache keeps the rest."
    }.freeze

    SPEC = Spec.new(
      name: NAME, label: "thinking", usage: USAGE, cost_notes: COST_NOTES,
      parse: lambda { |word|
        level = word.to_sym
        if Thinking::LEVELS.include?(level)
          [true, SETTABLE.include?(level) ? level : nil]
        else
          [false, nil]
        end
      },
      own: lambda(&:thinking_override),
      explained: ->(engine, own) { engine.thinking_explained(own: own) },
      set: ->(engine, own) { engine.thinking_override = own },
      cache_cost: lambda { |engine, from, to|
        engine.respond_to?(:thinking_change_cost) ? engine.thinking_change_cost(from, to) : engine.thinking_cache_cost
      },
      follows: "chi web --thinking / SAMAGOTCHI_THINKING_LEVEL, the model, its host, then thinking.level",
      first_line: lambda { |explained|
        sent = explained.model_levels&.dig(:runs_at, explained.level.to_s)
        "thinking: #{explained.label}#{", runs at #{sent} on this model" if sent}"
      },
      extra_line: lambda { |_engine, explained|
        levels = explained.model_levels
        if levels&.dig(:always_thinks) && %w[unlisted failed].include?(levels[:why].to_s)
          next "  this model always thinks"
        end
        next unless levels && !%w[unlisted failed].include?(levels[:why])

        supported = levels[:levels]
        next unless supported

        default = levels[:model_default]
        parts = []
        parts << "its default: #{default}" if default
        parts << "it always thinks" if levels[:always_thinks]
        suffix = parts.empty? ? "" : " (#{parts.join("; ")})"
        "  this model's levels: #{supported.join(", ")}#{suffix}"
      }
    )
  end
end
