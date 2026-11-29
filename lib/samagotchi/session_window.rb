# frozen_string_literal: true

require_relative "config"

module Samagotchi
  # How far back a report over the saved sessions reads: days, capped by the
  # retention (`session.retention_days`), and how many sessions, capped by
  # `session.max_count`. A setting that isn't a positive number caps nothing.
  # Unlike SessionRetention's resolvers (what the sweep keeps), these only
  # ever lower the caller's own limit. `chi toolkit report` reads its window here.
  module SessionWindow
    module_function

    # @param requested [Integer] the days asked for
    # @param max [Integer] the caller's own cap
    # @return [Integer]
    def days(requested, max: 14)
      retention = Config.get("session.retention_days").to_i
      cap = retention.positive? ? [retention, max].min : max
      [requested, cap].min
    end

    # @param max [Integer] the caller's own cap
    # @return [Integer]
    def max_sessions(max: 500)
      count = Config.get("session.max_count").to_i
      count.positive? ? [max, count].min : max
    end
  end
end
