# frozen_string_literal: true

require_relative "../plugin/loader"
require_relative "../plugin/reload_words"
require_relative "../plugin/runtime"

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

      # From Plugin::Runtime#state's rows: only the installed ones (a
      # plugin that runs but left the disk was never listed), in their
      # order; failed to load and not loaded alike are "not loaded".
      # @return [String]
      def all
        return "this session loads no plugins" unless @runtime

        rows = @runtime.state.select(&:installed).map { |state_row| row(state_row) }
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

      # One bundle of bare /reload's list (a Plugin::Runtime::Row).
      def row(state_row)
        name = state_row.bundle
        return "- #{name}: not loaded in this worker" unless state_row.state == "running"

        hash = state_row.code_hash
        parts = ["- #{name}@#{hash[0, SHOWN]}, #{Plugin::ReloadWords.origin_words(origin(state_row.origin))}"]
        disk = state_row.installed[:hash]
        parts << "on disk #{disk[0, SHOWN]}" if disk && disk != hash
        failure = state_row.failure
        parts << "marked failed (#{failure[:hook]})" if failure && failure[:kind] == "hook"
        parts.join("; ")
      end

      # A row's origin ({kind:, path:}) as the Plugin::Origin the words take.
      def origin(origin)
        origin && Plugin::Origin.new(kind: origin[:kind].to_sym, path: origin[:path])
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
