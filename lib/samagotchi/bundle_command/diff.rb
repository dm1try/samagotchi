# frozen_string_literal: true

require_relative "../text_diff"
require_relative "../memory_bundle/file_state"
require_relative "../memory_bundle/text_merge"

module Samagotchi
  class BundleCommand
    # The real, user-facing differences of an installed bundle. The command
    # keeps flag parsing and the bundle walk here; this class reads the three
    # texts and renders them without changing any files.
    class Diff
      PROMPT_LINES = 200

      def initialize(stdout:)
        @stdout = stdout
      end

      def memory(prov, target_dir, key, full: false)
        state = MemoryBundle::FileState.of(key, record: prov.record, provenance: prov, target_dir: target_dir, source_dir: nil)
        @stdout.puts "=== #{key} ==="
        return full_memory(prov, state, key) if full

        print_comparison("Your changes", state.paths[:base], state.paths[:current])
        return unless state.marked?

        incoming = prov.incoming_path(key)
        print_comparison("What the new version changes (#{prov.record.version})", state.paths[:base], incoming, after_role: :incoming)
        print_clashes(state.paths[:base], state.paths[:current], incoming)
      end

      def plugin(prov, record, file, full: false)
        base = prov.plugin_base_path(file)
        current = File.join(prov.plugin_dir, file)
        @stdout.puts "=== plugin/#{file} ==="
        if full
          print_side("Old version (provenance)", base, :old)
          print_side("Your file (on-disk)", current, :current)
        else
          print_comparison("Your changes", base, current, headings: false)
        end
        requires_chi = record.manifest.requires_chi
        @stdout.puts "--- metadata: sha256=#{record.plugin_shas[file]}#{" requires_chi=#{requires_chi}" if requires_chi}"
      end

      # The agent gets the same three-way view as the command, but each diff
      # is capped at 200 lines. The paths stay in the prompt so a cut diff never
      # hides the complete text from the agent.
      def conflict_prompt(bundle_name, conflicts, expanded_source)
        version = MemoryBundle::Provenance.new(name: bundle_name).record&.version
        lines = [
          "Memory bundle upgrade has conflicts that need interactive resolution.",
          "Bundle: #{bundle_name}",
          "Source: #{expanded_source}",
          "Conflicts (#{conflicts.size} file(s)):"
        ]
        cut = false
        conflicts.each do |file_key, info|
          lines << "  - #{file_key}"
          lines << "    old text: #{info[:base]}"
          lines << "    your file: #{info[:current]}"
          lines << "    incoming: #{info[:incoming]} (new bundle version)"
          your = comparison(info[:base], info[:current], max_lines: PROMPT_LINES)
          incoming = comparison(info[:base], info[:incoming], max_lines: PROMPT_LINES, after_role: :incoming)
          lines << "    Your changes:"
          lines.concat(prompt_lines(your, "no changes of yours"))
          lines << "    What the new version changes (#{version}):"
          lines.concat(prompt_lines(incoming, "no changes in the new version"))
          cut ||= your[:truncated] || incoming[:truncated]
          clashes = clash_lines(info[:base], info[:current], info[:incoming])
          next unless clashes

          lines << "    Both changed:"
          lines.concat(clashes.map { |line| "    #{line}" })
        end
        if cut
          lines << "    One or more diffs were cut at 200 lines; the full files are at the three paths above."
        end
        lines << ""
        lines << "Your task: resolve each conflict by editing the file in place using the memory_write tool."
        lines << "Use memory_read to inspect current content if needed. The correct scope for memory_write is the bundle's scope."
        lines << "When all conflicts are resolved, type /exit to finish. If you stop early, the files stay as they are (the rest of the upgrade is already applied)."
        lines.join("\n")
      end

      private

      def full_memory(prov, state, key)
        print_side("Old version (provenance)", state.paths[:base], :old)
        print_side("Your file (on-disk)", state.paths[:current], :current)
        return unless state.marked?

        print_side("New version (#{prov.record.version})", prov.incoming_path(key), :incoming)
      end

      def print_comparison(label, before_path, after_path, after_role: :current, max_lines: Float::INFINITY, headings: true)
        result = comparison(before_path, after_path, max_lines: max_lines, after_role: after_role, headings: headings)
        if !result[:error] && result[:text].empty?
          @stdout.puts(label == "Your changes" ? "no changes of yours" : "no changes in the new version")
          return
        end

        @stdout.puts "#{label}:"
        if result[:error]
          Array(result[:error]).each { |error| @stdout.puts error }
          if result[:current]
            @stdout.puts "--- Your file (on-disk) ---"
            @stdout.puts TextDiff.clean(result[:current])
          end
        else
          @stdout.puts paint(result[:text])
        end
      end

      def print_side(label, path, role)
        @stdout.puts "--- #{label} ---"
        status, text = read(path)
        @stdout.puts(status == :ok ? TextDiff.clean(text) : read_error(role, status))
      end

      def print_clashes(base, current, incoming)
        lines = clash_lines(base, current, incoming)
        return unless lines

        @stdout.puts "Both changed:"
        lines.each { |line| @stdout.puts line }
      end

      # A comparison is either TextDiff's result or plain sentences. Missing
      # and unreadable files are data here, never exceptions from the command.
      def comparison(before_path, after_path, max_lines:, after_role: :current, headings: true)
        before_status, before = read(before_path)
        after_status, after = read(after_path)
        errors = []
        errors << read_error(:old, before_status) unless before_status == :ok
        errors << read_error(after_role, after_status) unless after_status == :ok
        current = after_role == :current && after_status == :ok ? after : nil
        return { error: errors, current: current } unless errors.empty?

        TextDiff.unified(before, after, headings: headings, max_lines: max_lines, max_bytes: Float::INFINITY)
      end

      def read(path)
        return [:missing, nil] unless path && File.exist?(path)

        [:ok, File.binread(path)]
      rescue SystemCallError, IOError
        [:unreadable, nil]
      end

      def read_error(role, status)
        case [role, status]
        when %i[old missing] then "no saved old text (an older install)."
        when %i[old unreadable] then "the saved old text can't be read."
        when %i[current missing] then "the file on disk is missing."
        when %i[current unreadable] then "the file on disk can't be read."
        when %i[incoming missing] then "the bundle's saved copy is missing."
        when %i[incoming unreadable] then "the bundle's saved copy can't be read."
        end
      end

      # The non-union hunks of git's three-way merge, grouped by heading.
      # nil means a side could not be read; no clashes gets an explicit line.
      def clash_lines(base, current, incoming)
        sides = [read(base), read(current), read(incoming)]
        return nil unless sides.all? { |status, _| status == :ok }

        result = MemoryBundle::TextMerge.merge(base: sides[0][1], ours: sides[1][1], theirs: sides[2][1])
        return ["couldn't determine clashes (#{result.why})."] if result.status == :failed

        counts = result.hunks.reject(&:union?).map { |hunk| hunk.heading }.tally
        return ["no clashes"] if counts.empty?

        counts.map do |heading, count|
          name = heading.to_s.empty? ? "no heading" : heading
          "#{name}: #{count} place#{"s" unless count == 1}"
        end
      end

      def prompt_lines(result, no_changes)
        return Array(result[:error]).map { |error| "    #{error}" } if result[:error]
        return ["    #{no_changes}"] if result[:text].empty?

        result[:text].lines.map { |line| "    #{line.chomp}" }
      end

      def paint(text)
        return text unless color?

        text.each_line.map do |line|
          ending = line.end_with?("\n") ? "\n" : nil
          body = ending ? line[0...-1] : line
          if body.start_with?("+")
            "\e[32m#{body}\e[0m#{ending}"
          elsif body.start_with?("-")
            "\e[31m#{body}\e[0m#{ending}"
          else
            line
          end
        end.join
      end

      def color?
        return false unless @stdout.respond_to?(:tty?) && @stdout.tty?
        return false if ENV.key?("NO_COLOR")

        ENV.fetch("TERM", "") != "dumb"
      end
    end
  end
end
