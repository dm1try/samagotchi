# frozen_string_literal: true

require_relative "../config"

module Samagotchi
  module Config
    # What is wrong with config.yml's `system_one: {judgments: {…}}`: a map
    # entry bypasses the registry, so its keys and mode are checked here (an
    # unquoted on/off is a boolean). An undeclared name can only be told once
    # the plugins have loaded (SystemOne::Judgments#warn_undeclared).
    module Judgments
      # @param value [Object] what `judgments:` holds
      # @return [Array<String>]
      def self.problems(value)
        return value.nil? ? [] : ["config: 'system_one.judgments' must be a mapping of judgments; ignored"] unless value.is_a?(Hash)

        value.flat_map do |name, entry|
          where = "system_one.judgments.#{name}"
          if RESERVED_JUDGMENTS.include?(name.to_s.split(".").first)
            next ["config: #{where}: core's judgments take no settings of their own; ignored (see docs/system-one.md)"]
          end
          next ["config: #{where} must be a mapping of #{JUDGMENT_ENTRY_KEYS.join(", ")}; ignored"] unless entry.is_a?(Hash)

          unknown = (entry.keys.map(&:to_s) - JUDGMENT_ENTRY_KEYS).map do |k|
            Config.unknown_key_message("#{where}.#{k}", k, JUDGMENT_ENTRY_KEYS, prefix: "#{where}.")
          end
          mode = entry.key?("mode") && Config.judgment_mode(entry["mode"]).nil? ? ["config: #{where}.mode must be off, audit or on; it is off"] : []
          text = %w[host model].reject { |k| entry[k].nil? || entry[k].is_a?(String) }.map { |k| "config: #{where}.#{k} must be text" }
          unknown + mode + text
        end
      end
    end
  end
end
