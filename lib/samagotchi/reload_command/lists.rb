# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../plugin/loader"
require_relative "../plugin/reload_words"
require_relative "../plugin/start_lines"

module Samagotchi
  class ReloadCommand
    # The two lists of /reload (hot reload B, S8): bare /reload, every
    # installed bundle with a plugin (the hash that runs, where it came
    # from, the hash on disk when it is another one, a failed mark), and
    # /reload NAME --list, the versions of NAME this worker kept. In the
    # session these are what is true: chi self and chi bundle status read
    # the disk and know no trial.
    class Lists
      NAME = Plugin::ReloadWords::NAME
      SHOWN = Plugin::ReloadWords::SHOWN

      # @param runtime [Plugin::Runtime, nil] what runs (Engine#plugin_runtime),
      #   nil when the session loads no plugins
      def initialize(runtime:)
        @runtime = runtime
      end

      # @return [String]
      def all
        return "this session loads no plugins" unless @runtime

        rows = InstalledBundles.standings(holding: :plugin).map { |standing| row(standing) }
        return "no installed bundle has a plugin" if rows.empty?

        ["the plugins in this worker (`#{NAME} NAME --list` shows one's kept versions):", *rows].join("\n")
      end

      # @return [Array(String, Symbol, Array, nil)] ReloadCommand#run's reply
      def versions(name)
        return ["this session loads no plugins", :error, [], nil] unless @runtime

        text = versions_text(name)
        text ? [text, :ok, [], nil] : ["this worker kept no version of #{name}", :error, [], nil]
      end

      # The versions of +name+ this worker kept, one per line, nil for none.
      # @return [String, nil]
      def versions_text(name)
        versions = @runtime&.versions or return nil
        list = versions.list(name)
        return nil if list.empty?

        running = versions.running(name)&.code_hash
        count = "#{list.size} version#{"s" unless list.size == 1}"
        ["#{name}: #{count} kept in this worker, the newest run first:",
         *list.map { |version| "- #{version.code_hash[0, SHOWN]} #{states(version, running).join(", ")}" }].join("\n")
      end

      private

      # One bundle of bare /reload's list.
      def row(standing)
        name = standing.name
        running = @runtime.record(name)
        return "- #{name}: not loaded in this worker" unless running

        kept = @runtime.versions.running(name)
        parts = ["- #{name}@#{running.code_hash[0, SHOWN]}, #{Plugin::ReloadWords.origin_words(kept&.origin || running.origin)}"]
        disk = Plugin::StartLines.installed_hash(name)
        parts << "on disk #{disk[0, SHOWN]}" if disk && disk != running.code_hash
        parts << "marked failed (#{kept.failure.hook})" if kept&.failure
        parts.join("; ")
      end

      # What a kept version is, in order: running or loaded, failed,
      # refused, asked, its bytes dropped; where it came from; when it last
      # became the running one.
      def states(version, running)
        words = []
        if version.code_hash == running then words << "running"
        elsif version.loaded? then words << "loaded"
        end
        words << "failed (#{version.failure.hook}: #{version.failure.error})" if version.failure
        words << "refused (#{version.refused})" if version.refused
        if version.asked
          words << "a question is open (`#{NAME} #{version.bundle} --to #{version.code_hash[0, SHOWN]} --yes` applies it)"
        end
        words << "read, never loaded" if words.empty?
        words << "its bytes dropped" if version.dropped?
        words << Plugin::ReloadWords.origin_words(version.origin)
        words << "ran #{version.ran_at.strftime("%H:%M:%S")}" if version.ran_at
        words
      end
    end
  end
end
