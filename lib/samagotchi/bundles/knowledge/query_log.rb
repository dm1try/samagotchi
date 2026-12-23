# frozen_string_literal: true

# The knowledge bundle's query log (manifest.yml plugin: parts:):
# queries.jsonl beside a catalog's index, 0600, one line per search (what
# was asked, what it found, how long it took) and, raw, the next tool calls
# of the same turn after it ({after:, tool:, arg:}, arg the call's target).
# Nothing is classified here and nothing leaves the machine: the knowledge
# page (scripts/knowledge.rb) reads it (docs/internals/knowledge.md). At MAX bytes it moves to
# queries.1.jsonl (one kept).
require "fileutils"
require "json"

class Plugin
  class QueryLog
    FILE = "queries.jsonl"
    OLD = "queries.1.jsonl"
    MAX = 5 * 1024 * 1024
    # A follow-up's arg: a plugin call's first of these args, cut (a
    # built-in's is its path, else its main argument: QueryLog.arg).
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

    # The model a line names: the id the session's host runs (the last of its
    # names), and the configured ref when it isn't that ("main:served");
    # model_unknown while there is no id.
    def self.model_fields(ctx)
      id = ctx.model_names.last
      fields = { model: id }
      fields[:model_configured] = ctx.model if ctx.model && ctx.model != id
      fields[:model_unknown] = true if id.nil?
      fields
    end

    # A plugin call's (args:) path / name / url / open / query arg, or
    # only +keys+; a built-in's (Tools::BuiltinCalls.build: no args:) path,
    # else its content (read's path, execute's command; path first, so a
    # write logs its file, not its body), never its name. Cut; nil
    # without one.
    def self.arg(call, keys: ARG_KEYS)
      return nil unless call.is_a?(Hash)

      args = call[:args] || call["args"]
      candidates = args.is_a?(Hash) ? keys.map { |key| args[key] || args[key.to_sym] } : [call[:path], call[:content]]
      value = candidates.find { |candidate| candidate.is_a?(String) && !candidate.empty? }
      value&.[](0, ARG_CHARS)
    end
  end
end
