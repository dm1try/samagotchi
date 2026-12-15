# frozen_string_literal: true

require_relative "log"

module Samagotchi
  # The entries a plugin tool says it found during its own run. The slot is
  # per handler thread so a plugin context remains safe to share.
  module ToolFound
    CURRENT = :samagotchi_tool_found
    MAX_ENTRIES = 20
    MAX_TEXT = 2_000
    KINDS = %w[memory file url].freeze

    module_function

    def current = Thread.current[CURRENT]

    def collect
      previous = Thread.current[CURRENT]
      Thread.current[CURRENT] = []
      yield
      Thread.current[CURRENT]
    ensure
      Thread.current[CURRENT] = previous
    end

    def add(entry)
      list = current
      unless list
        Log.warn(:plugins, "tool_found_rejected", reason: "no open slot")
        return
      end
      unless valid?(entry) && list.length < MAX_ENTRIES
        Log.warn(:plugins, "tool_found_rejected", reason: list.length >= MAX_ENTRIES ? "too many entries" : "invalid entry")
        return
      end

      list << entry.slice(:kind, :name, :path, :url).transform_keys(&:to_sym)
    end

    def valid?(entry)
      return false unless entry.is_a?(Hash) && KINDS.include?(entry[:kind].to_s)

      key = { "memory" => :name, "file" => :path, "url" => :url }[entry[:kind].to_s]
      value = entry[key]
      value.is_a?(String) && !value.empty? && value.length <= MAX_TEXT
    end
    private_class_method :valid?
  end
end
