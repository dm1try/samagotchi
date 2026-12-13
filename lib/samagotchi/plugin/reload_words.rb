# frozen_string_literal: true

require_relative "../installed_bundles"
require_relative "../shown_text"

module Samagotchi
  module Plugin
    # /reload's words that more than the command says (hot reload B): the
    # command's name, how many of a hash's characters an answer shows, the
    # context note's (plan C2), the
    # ways back a version's first hook failure names (the Engine's
    # hook_failed reads them without loading ReloadCommand), and where a
    # version came from.
    module ReloadWords
      NAME = "/reload"
      # The hash's first characters an answer shows (and a question's line
      # names).
      SHOWN = 8
      # Api#counts' words, one of each (what a reload registered, what keeps
      # one out; `chi self plugins` says the same).
      COUNT_WORDS = { commands: "command", tools: "tool", hooks: "hook", annotations: "annotation", services: "service",
                      inits: "init task", toolkits: "toolkit", prompt_sections: "prompt section",
                      tool_sources: "tool source", peers: "peer", audiences: "audience", judgments: "judgment" }.freeze
      # The context note a switch and a switched-to version's first hook
      # failure put into the session (Engine#plugin_note): its source, and
      # the line each ends with after the words the user got.
      NOTE_SOURCE = "plugins"
      # The sentence a note the agent reads after a /reload answer ends
      # with: the answer is the person's (it names /reload forms), so the
      # agent is told its own road. Only in a note's text, never in the
      # answer a person's row shows.
      AGENT_ROAD = "The agent asks with plugin_reload (from:, back: true, to:, out: true); #{NAME} is the user's.".freeze
      SWITCH_NOTE = "The user reloaded it. `chi self plugins` says what runs now. #{AGENT_ROAD}".freeze
      # An out's (a test bundle taken out: plan J1), which counts as a switch.
      OUT_NOTE = "The user took it out. `chi self plugins` says what runs now. #{AGENT_ROAD}".freeze
      # The ways the hook failure note names (plan D: the agent asks too).
      HOOK_NOTE = "The user types #{NAME}; the agent asks with plugin_reload.".freeze
      # The limit of /reload NAME for a bundle installed after a worker
      # started, said where it is offered before anything is built (chi
      # bundle install's Plugin line, chi self plugins' row): plan J2.
      START_ONLY = "; a plugin with init tasks, a tool source, audiences or judgments still needs a restart"

      # A /reload form as a person's line or as the agent's call, bare (the
      # caller adds its backticks): "/reload probe --out" and
      # 'plugin_reload(bundle: "probe", out: true)'; +form+ is
      # ReloadCommand::Line's (:installed, :from, :back, :to, :out, :list).
      # +path+ and +hash+ default to the words PATH and HASH.
      # @return [String]
      def self.way(bundle, form, agent:, path: nil, hash: nil)
        path ||= "PATH"
        hash ||= "HASH"
        unless agent
          flag = { installed: nil, from: "--from #{path}", back: "--back", to: "--to #{hash}", out: "--out", list: "--list" }
          return [NAME, bundle, flag.fetch(form)].compact.join(" ")
        end
        return "chi self plugins #{bundle}" if form == :list

        arg = { installed: nil, from: "from: #{path.inspect}", back: "back: true", to: "to: #{hash.inspect}", out: "out: true" }
        "plugin_reload(#{["bundle: #{bundle.inspect}", arg.fetch(form)].compact.join(", ")})"
      end

      # A helper name a plugin's require_relative gives that is shown as it
      # is: a plain path, short. Anything else is the plugin's own text
      # (it could read as a sentence on the approval card): "another file".
      PLAIN_HELPER = %r{\A[A-Za-z0-9_./-]{1,80}\z}
      # The most helper names shown, then "and N more".
      HELPERS_SHOWN = 3

      # +names+ (Loader::Source#relative_requires) in words: the plain ones
      # (PLAIN_HELPER, ".rb" added as Ruby does, ShownText.escape'd), at
      # most HELPERS_SHOWN, then "and N more" counted over every name; a
      # name that isn't plain only counts ("another file"). Nil for none.
      # @return [String, nil]
      def self.helper_names(names)
        # "helper" and "helper.rb" are one file; a name that isn't plain stays its own.
        names = Array(names).map(&:to_s).map do |name|
          next name unless name.match?(PLAIN_HELPER)

          [name.end_with?(".rb") ? name : "#{name}.rb"]
        end.uniq
        return nil if names.empty?

        shown = names.grep(Array).first(HELPERS_SHOWN).map { |(name)| ShownText.escape(name) }
        rest = names.size - shown.size
        return (rest == 1 ? "another file" : "#{rest} other files") if shown.empty?

        rest.positive? ? "#{shown.join(", ")} and #{rest} more" : shown.join(", ")
      end

      # The bundle a switch's note is about (ReloadCommand: the answer,
      # which starts with the bundle's name, then SWITCH_NOTE or an out's
      # OUT_NOTE), nil for any other note's text.
      # @return [String, nil]
      def self.switch_note_bundle(text)
        text = text.to_s
        text.end_with?(SWITCH_NOTE, OUT_NOTE) ? text[/\A[^\s@:]+/] : nil
      end

      # The ways back from a version whose hook failed, for the first failure
      # line of that version (HookRoutes#plugin_hook_failed's also:), nil
      # when there is nowhere to go: --back's version, when this worker has
      # one, and the installed one, when the running version came from a
      # trial folder and the installed one loaded at this worker's start;
      # for a test bundle (from a folder, not installed: plan J1) the way
      # out in its place. Each a person's #way (HOOK_NOTE names the agent's).
      # +code_hash+: the version that failed (the marking failure's own),
      # which in a reload's window is not yet the running one; the running
      # one without it.
      # @param versions [Plugin::KeptVersions, nil]
      # @return [String, nil]
      def self.ways_back(versions, bundle, code_hash: nil)
        failed = code_hash ? versions&.matching(bundle, code_hash)&.first : versions&.running(bundle)
        return nil unless failed

        ways = []
        back = versions.last_good(bundle, except: failed.code_hash)
        ways << "`#{way(bundle, :back, agent: false)}` loads #{back.code_hash[0, SHOWN]}" if back
        if failed.origin.kind == :folder
          if InstalledBundles.standing(bundle).nil? then ways << "`#{way(bundle, :out, agent: false)}` takes it out"
          elsif versions.start_version(bundle) then ways << "`#{way(bundle, :installed, agent: false)}` loads the installed one"
          end
        end
        return nil if ways.empty?

        "#{bundle}@#{failed.code_hash[0, SHOWN]} is marked failed: #{ways.join("; ")}"
      end

      # Where a version came from, in an answer's words ("a trial from
      # /path", "the version this worker started on"; a folder's of a bundle
      # that is not installed, "a test bundle from /path": plan J1).
      # @param origin [Plugin::Origin, nil]
      # @param installed [Boolean] the bundle is installed
      def self.origin_words(origin, installed: true)
        case origin&.kind
        when :start then "the version this worker started on"
        when :installed then "the installed one"
        when :dev then "the installed one (linked from #{origin.path})"
        when :folder then "#{installed ? "a trial" : "a test bundle"} from #{origin.path}"
        else "of unknown origin"
        end
      end
    end
  end
end
