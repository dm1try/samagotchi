# frozen_string_literal: true

require "json"
require "fileutils"
require "open3"
require "shellwords"
require "tempfile"
require_relative "../atomic_file"
require_relative "../chi_shim"

module Samagotchi
  module Plugin
    # The peer's start hook (claude-peer: Claude Code's SessionStart runs
    # `chi peer announce claude`, so a Claude lists itself here, takes a
    # wait and follows a resume): `/<peer> install-hook` shows the exact
    # line, the merged settings as a diff, the one file it writes and how to
    # remove it; `--yes` (the skill card's "Add the start hook") merges it
    # into the peer's user settings.json, keeping every other key, and only
    # in a command the user typed or tapped (ctx.user_typed?: it writes
    # another agent's settings). A bundle opts in with #start_hook? (codex-
    # peer doesn't: Codex reviews its own hooks, chi never bypasses that).
    module PeerStartHook
      HOOK_CARD_SUFFIX = "-hook"
      EVENT = "SessionStart"

      # Whether the bundle installs a start hook (claude-peer).
      def start_hook? = false

      private

      # The hook's one line. The sh test keeps a headless run (a nested
      # `claude -p`) from booting chi; subagents fire no SessionStart. `2>/dev/null
      # || true`: a failing hook shows the user "hook failed" with its stderr,
      # and under CHI_REMOTE bin/chi exits 2 before chi peer runs.
      def start_hook_line
        "[ \"$CLAUDE_CODE_SESSION_ATTENDED\" = 1 ] && #{Shellwords.escape(ChiShim.path)} peer announce " \
          "#{self.class::PEER} 2>/dev/null || true"
      end

      # The peer's user settings.json (under #peer_dir).
      def settings_file = File.join(peer_dir, "settings.json")

      # /<peer> install-hook [--yes]
      def install_hook(ctx, yes:)
        peer = self.class
        return peer::USAGE unless start_hook?

        current, merged, problem = merged_settings
        return "#{peer::COMMAND} install-hook: #{problem}" if problem
        return hook_card(ctx, current, merged) unless yes
        unless ctx.user_typed?
          return "#{peer::COMMAND} install-hook: it writes #{peer::APP}'s settings, so it runs only when you tap Add " \
                 "the start hook or type it"
        end

        write_hook(ctx, merged)
      end

      # [current text or nil, the merged JSON text, a problem or nil].
      def merged_settings
        file = settings_file
        current = File.file?(file) ? File.read(file) : nil
        data = current.nil? || current.strip.empty? ? {} : JSON.parse(current)
        return [current, nil, "#{file} isn't a JSON object: add the line by hand"] unless data.is_a?(Hash)

        [current, "#{JSON.pretty_generate(with_hook(data))}\n", nil]
      rescue JSON::ParserError
        [current, nil, "#{file} isn't JSON: fix it, or add the line by hand"]
      rescue SystemCallError => e
        [nil, nil, "couldn't read #{file}: #{e.message}"]
      end

      # +data+ with this bundle's start hook: an announce entry already there
      # (an older chi's path) replaced, else one matcher group added.
      def with_hook(data)
        hooks = data["hooks"].is_a?(Hash) ? data["hooks"] : {}
        groups = Array(hooks[EVENT]).map(&:dup)
        found = false
        groups = groups.map do |group|
          next group unless group.is_a?(Hash) && group["hooks"].is_a?(Array)

          group.merge("hooks" => group["hooks"].map do |hook|
            next hook unless ours?(hook)

            found = true
            hook.merge("command" => start_hook_line)
          end)
        end
        groups << { "hooks" => [{ "type" => "command", "command" => start_hook_line }] } unless found
        data.merge("hooks" => hooks.merge(EVENT => groups))
      end

      def ours?(hook) = hook.is_a?(Hash) && hook["command"].to_s.include?("peer announce #{self.class::PEER}")

      # The announce lines in the settings now ([] for none or unreadable).
      def installed_hook_lines
        data = JSON.parse(File.read(settings_file))
        Array(data.dig("hooks", EVENT)).flat_map { |group| group.is_a?(Hash) ? Array(group["hooks"]) : [] }
                                       .select { |hook| ours?(hook) }.map { |hook| hook["command"].to_s }
      rescue JSON::ParserError, SystemCallError, TypeError
        []
      end

      # :none, :current, or :stale (an announce line that isn't this chi's:
      # a moved chi home).
      def hook_state
        lines = installed_hook_lines
        return :none if lines.empty?

        lines.include?(start_hook_line) ? :current : :stale
      end

      # A status card's line about the hook, or nil.
      def hook_note
        return nil unless start_hook? && hook_state == :stale

        "the start hook points at a chi that is gone: add it again (#{self.class::COMMAND} install-skill, Add the start hook)"
      end

      def hook_card(ctx, current, merged)
        peer = self.class
        body = [hook_paragraph, "```diff\n#{settings_diff(current, merged)}\n```"]
        actions = hook_state == :current ? [] : [hook_action]
        ctx.card(id: "#{peer::STATUS_CARD}#{HOOK_CARD_SUFFIX}", title: "#{peer::NAME}'s start hook", body: body.join("\n\n"),
                 actions: actions)
        nil
      end

      # What the hook does, its exact line, the one file and how to remove it.
      def hook_paragraph
        peer = self.class
        "With the start hook, a #{peer::APP} session lists itself here when it starts, so `#{peer::COMMAND} pair` " \
          "finds it, a wait pairs on its own, and a resume keeps its pairing. It adds one `#{EVENT}` hook to " \
          "`#{settings_file}` (the one file it writes), every other key kept:\n\n```sh\n#{start_hook_line}\n```\n\n" \
          "To remove it, delete that #{EVENT} entry from the file."
      end

      def hook_action = { label: "Add the start hook", command: "#{self.class::COMMAND} install-hook --yes" }

      def write_hook(ctx, merged)
        target = settings_target
        FileUtils.mkdir_p(File.dirname(target))
        AtomicFile.write(target, merged, perm: (File.stat(target).mode & 0o777 if File.exist?(target)))
        ctx.card(id: "#{self.class::STATUS_CARD}#{HOOK_CARD_SUFFIX}", title: "#{self.class::NAME}'s start hook",
                 body: "Added to `#{settings_file}`. A #{self.class::APP} session started from now on lists itself " \
                       "here; one open now needs a restart (`claude --resume`), or say \"pair with chi\" there.")
        nil
      rescue SystemCallError => e
        "#{self.class::COMMAND} install-hook: couldn't write #{settings_file}: #{e.message}"
      end

      # The file the settings live in: a symlinked settings.json (a dotfiles
      # repo's) is written at its real path, so the link stays a link.
      # @raise [SystemCallError] a link to nowhere
      def settings_target = File.symlink?(settings_file) ? File.realpath(settings_file) : settings_file

      # `diff -u` of the settings now (none: empty) and the merged ones.
      def settings_diff(current, merged)
        Tempfile.create(["chi-settings-now", ".json"]) do |now|
          now.write(current.to_s)
          now.flush
          Tempfile.create(["chi-settings", ".json"]) do |after|
            after.write(merged)
            after.flush
            out, = Open3.capture2("diff", "-u", "--label", "settings.json now", "--label", "with the start hook",
                                  now.path, after.path)
            out.chomp
          end
        end
      rescue SystemCallError
        merged
      end
    end
  end
end
