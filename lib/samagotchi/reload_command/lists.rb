# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../plugin/loader"
require_relative "../plugin/reload_words"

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

      # @param engine [Engine] #plugin_registries, #plugin_load, #plugin_versions
      def initialize(engine:)
        @engine = engine
      end

      # @return [String]
      def all
        return "this session loads no plugins" unless @engine.plugin_registries

        rows = InstalledBundles.standings(holding: :plugin).map { |standing| row(standing) }
        return "no installed bundle has a plugin" if rows.empty?

        ["the plugins in this worker (`#{NAME} NAME --list` shows one's kept versions):", *rows].join("\n")
      end

      # @return [Array(String, Symbol, Array, nil)] ReloadCommand#run's reply
      def versions(name)
        return ["this session loads no plugins", :error, [], nil] unless @engine.plugin_registries

        text = versions_text(name)
        text ? [text, :ok, [], nil] : ["this worker kept no version of #{name}", :error, [], nil]
      end

      # The versions of +name+ this worker kept, one per line, nil for none.
      # @return [String, nil]
      def versions_text(name)
        versions = @engine.plugin_versions or return nil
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
        running = @engine.plugin_load(name)
        return "- #{name}: not loaded in this worker" unless running

        kept = @engine.plugin_versions&.running(name)
        parts = ["- #{name}@#{running.code_hash[0, SHOWN]}, #{Plugin::ReloadWords.origin_words(kept&.origin || running.origin)}"]
        disk = on_disk(standing)
        parts << "on disk #{disk[0, SHOWN]}" if disk && disk != running.code_hash
        parts << "marked failed (#{kept.failure.hook})" if kept&.failure
        parts.join("; ")
      end

      # The installed plugin's code hash now (a --dev install's linked
      # folder as it is), nil when it doesn't read.
      def on_disk(standing)
        return nil unless standing.usable? && standing.record.plugin

        Plugin::Source.read(InstalledBundles::Dir.new(name: standing.name).plugin_files(standing.record)).code_hash
      rescue StandardError # degrade-ok: the list leaves out a hash it can't read
        nil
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
