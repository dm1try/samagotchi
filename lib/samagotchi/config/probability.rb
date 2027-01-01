# frozen_string_literal: true

require_relative "../config"

module Samagotchi
  module Config
    # A setting that is the probability a judged call must reach to run
    # without its card: over 0 and up to 1. Any other value (-1 would let a
    # "no" pass, an empty one too) is NEVER, which no answer reaches.
    module Probability
      # Over every probability, and a number JSON can hold (the judgments log).
      NEVER = 2.0

      # @param raw [Object] as written in config.yml
      # @return [Float]
      def self.read(entry, raw)
        value = Float(raw.to_s.strip, exception: false)
        return value if value&.between?(0, 1) && value.positive?

        Log.warn(:config, "invalid_value", echo: "Warning: invalid value for #{entry.key}: #{raw.inspect} (a number over 0 and up to 1) — " \
                                                 "no call passes by it", key: entry.key)
        NEVER
      end
    end
  end
end
