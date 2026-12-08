# frozen_string_literal: true

module Samagotchi
  class SessionCommands
    module Help
      # /help's note per listed mid_turn (the web's command list says the same).
      MID_TURN_NOTES = { "anytime" => "mid-turn too", "depends" => "show: mid-turn too" }.freeze

      # /help: every command in the registry, or one command's usage and fields.
      # The session's commands come first, then the bundles', then the UIs'
      # own (marked by UI), each group by name.
      # @return [String]
      def help_listing
        entries = help_entries
        width = entries.map { |entry| SessionCommandCatalog.display_name(entry).length }.max || 0
        "commands:\n#{entries.map { |entry| help_line(entry, width) }.join("\n")}"
      end

      # Where a UI's own entry runs, for /help: the attached TUI is
      # "terminal" (also for no uis: the terminal), then "web". An older
      # worker's :repl is no UI any more.
      # @param uis [Array<Symbol>, nil]
      # @return [String] "terminal", "web", "terminal and web"
      def ui_words(uis)
        return "terminal" if uis.nil?

        words = uis.include?(:attached) ? ["terminal"] : []
        words << "web" if uis.include?(:web)
        words.join(" and ")
      end

      private

      def help_command(text)
        return reply(help_listing) if text.strip.empty?

        name = text.strip
        name = "/#{name}" unless name.start_with?("/", "!")
        entries = help_entries
        entry = entries.find { |item| item.name.casecmp?(name) }
        entry ||= @registry.entries.find { |item| item.fallback && item.name.casecmp?(name) }
        return reply("/help: no command #{name}", status: :error) unless entry

        if entry.params
          reply([entry.params.usage(entry.name), *entry.params.field_lines].join("\n"))
        else
          width = [entries.map { |item| SessionCommandCatalog.display_name(item).length }.max || 0,
                   SessionCommandCatalog.display_name(entry).length].max
          reply(help_line(entry, width))
        end
      end

      # A name with a UI's entry and the session's (/recap) is listed once,
      # as the session's (registered first).
      def help_entries
        @registry.entries.reject(&:fallback).uniq(&:name).sort_by { |entry| [help_group(entry), entry.name] }
      end

      def help_line(entry, width)
        notes = []
        notes << entry.source unless entry.source == "core"
        notes << "fields: #{entry.params.names.join(", ")}" if entry.params
        if entry.private_command
          notes << "answers only where it was asked"
        elsif MID_TURN_NOTES[entry.mid_turn_label]
          notes << MID_TURN_NOTES[entry.mid_turn_label]
        end
        notes << "#{ui_words(entry.uis)} only" if entry.local
        line = "  #{SessionCommandCatalog.display_name(entry).ljust(width)}  #{entry.description}"
        notes.empty? ? line : "#{line}  (#{notes.join("; ")})"
      end

      def help_group(entry)
        return 2 if entry.local

        entry.source == "core" ? 0 : 1
      end
    end
  end
end
