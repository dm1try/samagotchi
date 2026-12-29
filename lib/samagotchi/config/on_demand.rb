# frozen_string_literal: true

module Samagotchi
  module Config
    # config.yml's `bundle: {on_demand: [btw]}`: the bundles a new session
    # starts without (SessionBundles.configured).
    module OnDemand
      USAGE = "bundle: takes only on_demand:, a list of bundles ([btw, mermaid])"

      # @param section [Object] what `bundle:` holds: on_demand is a list of
      #   names, or one string (a comma list too)
      # @return [Array<String>] each name once; [] when absent or anything
      #   else (.problems says so)
      def self.names(section)
        raw = section["on_demand"] if section.is_a?(Hash)
        items = raw.is_a?(String) ? [raw] : raw
        return [] unless items.is_a?(Array) && items.all?(String)

        items.flat_map { |item| item.split(",") }.map(&:strip).reject(&:empty?).uniq
      end

      # The section holds one key, and is one letter from bundles: (each
      # bundle's settings): one line for the first thing that is wrong with
      # it, naming both.
      # @return [Array<String>]
      def self.problems(section)
        return [] if section.nil?
        return ["config: 'bundle' must be a mapping; ignored: #{USAGE}"] unless section.is_a?(Hash)

        unknown = section.keys.map(&:to_s) - ["on_demand"]
        return ["config: unknown key 'bundle.#{unknown.first}': #{USAGE}; a bundle's settings go under bundles:"] if unknown.any?

        names = section["on_demand"]
        return [] if names.nil? || names.is_a?(String) || (names.is_a?(Array) && names.all?(String))

        ["config: 'bundle.on_demand' must be a list of bundles ([btw, mermaid]); ignored"]
      end
    end
  end
end
