# frozen_string_literal: true

# The knowledge bundle's query log (manifest.yml plugin: parts:):
# queries.jsonl beside a catalog's index, 0600, one line per search (what
# was asked, what it found, how long it took) and, raw, the next tool calls
# of the same turn after it ({after:, tool:, arg:}). Nothing is classified
# here and nothing leaves the machine: an offline script reads it when the
# embeddings gate is checked (docs/internals/knowledge.md). At MAX bytes it
# moves to queries.1.jsonl (one kept).
require "fileutils"
require "json"

class Plugin
  class QueryLog
    FILE = "queries.jsonl"
    OLD = "queries.1.jsonl"
    MAX = 5 * 1024 * 1024
    # A follow-up's arg: the call's first of these fields, cut.
    ARG_KEYS = %w[path name url open query].freeze
    ARG_CHARS = 200

    def initialize(dir)
      @dir = dir
    end

    def path = File.join(@dir, FILE)

    def append(record)
      FileUtils.mkdir_p(@dir, mode: 0o700)
      File.rename(path, File.join(@dir, OLD)) if File.size?(path).to_i >= MAX
      File.open(path, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_EX)
        file.write("#{JSON.generate(record)}\n")
      end
    rescue SystemCallError, JSON::GeneratorError
      nil
    end

    # The call's path / name / url / open / query field (its args, or
    # only +keys+), nil without one.
    def self.arg(call, keys: ARG_KEYS)
      return nil unless call.is_a?(Hash)

      args = call[:args] || call["args"]
      args = call unless args.is_a?(Hash)
      keys.each do |key|
        value = args[key] || args[key.to_sym]
        return value.to_s[0, ARG_CHARS] if value.is_a?(String) && !value.empty?
      end
      nil
    end
  end
end
