# frozen_string_literal: true

require_relative "../config"
require_relative "../memory_paths"
require_relative "../paths"
require_relative "../guardrails/approval"
require_relative "../guardrails/chi_dirs"
require_relative "../guardrails/path_resolve"
require_relative "../guardrails/pair_command"
require_relative "../guardrails/parent_approvals"
require_relative "../guardrails/shell_lex"
require_relative "../guardrails/shell_paths"

module Samagotchi
  module SystemOne
    # The calls System 1 may never answer for, whatever the rule's record
    # says: one that changes chi itself. An auto-allow on config.yml, the
    # hooks, the installed bundles or the guardrails store would let the
    # agent widen its own guardrails without the user (docs/guardrails.md,
    # "System 1"). The memories dir is deliberately not one of them:
    # reading and appending a memory file stays eligible.
    #
    # A file tool's paths and a shell command's words are judged against
    # the same dirs (.chi_dirs: chi's whole state dir among them). The
    # words are resolved as Guardrails::ShellPaths resolves them (cd
    # chains, ~, $HOME and the XDG dirs, symlinks, `..` both ways), under
    # chi's env and the call's env: when the caller hands its Targets; one
    # landing in chi's dirs outside the memories refuses.
    # The memories text is taken out of the command (the exemption) only
    # when its text shows no climb (CLIMB: a `..`, a `$`, backticks, a `~`
    # other than the home one, `cd -`) and every word either resolved or is
    # data (Words#plain: a script or heredoc body, a phrase, a glob with no
    # `/`) read while the dir was known. A word the walk can't follow
    # otherwise (`${PWD%/*}`, `$(dirname $PWD)`, `cd -`) may climb out of the
    # memories dir without saying so, so its memories text stays in and the
    # text check refuses it. So does a script an interpreter or shell runs
    # that climbs by its own calls (SCRIPT_CLIMB: os.pardir, dirname,
    # chdir, Dir.pwd, Path.parent, rindex, a slice from the end), and one
    # chi can't see: a script file it names, or stdin
    # (Guardrails::PairCommand.script_source). A heredoc or phrase that is
    # only written (cat >> note <<EOF) is data whatever it says.
    #
    # Pure: it only reads the paths as this process's environment names them,
    # and answers on the approval's own facts (Guardrails::Approval.payload's
    # approval:), the same shape ParentApprovals.protected_facts? takes.
    module SelfProtect
      # The rules that let one agent answer chi's questions: an auto-allow
      # there is one agent approving another's, so the user decides them even
      # when they are listed in `guardrails.system_one.rules`; and a
      # schedule's condition (chi-schedule-if), a shell command chi's tick
      # runs later, outside every gate, which only the owner sets.
      # And plugin-switch: plugin code an agent asked to load into its own
      # session (Plugin::AgentSwitch), which tool approvals never see again.
      # And llm-context-wipe: a plugin that stops sending more than half
      # of the conversation in one turn (LLMContextBatch::Guard), and
      # llm-context-edit: a plugin changing a message that is not the model's.
      NEVER_AUTO = %w[chi-answer-piped chi-answer-http chi-command-http chi-broadcast chi-send-edits chi-schedule-if plugin-switch
                      llm-context-wipe llm-context-edit].freeze
      # chi's default state dir as a shell command may spell it when the
      # settings point elsewhere (the sessions and the guardrails store live
      # there).
      DEFAULT_STATE_TEXT = %r{\B~/\.local/state/samagotchi}
      # The characters that end a shell word: a memories path in a command
      # ends at the first one.
      WORD_END = %q{[\s'"`;&|<>(){}:,]}

      # A climb out of a dir as a command's text may spell it: a `..`
      # segment (`cd ..;`, `../x`, inside a script body too), any `$`
      # expansion or backticks, a `~` that isn't the home one (`~-`, `~+`,
      # `~user`), or `cd -` / `pushd -`.
      CLIMB = Regexp.union(
        /(?<![\w.])\.\.(?![\w.])/, /[$`]/, %r{(?:\A|[\s=:'"(])~(?![/\s'";&|)]|\z)},
        /(?:\A|[\s;&|(])(?:cd|pushd)\s+-(?=[\s;&|)]|\z)/
      )

      # An interpreter's own calls that climb out of a dir or cut a path
      # from its end, as a script body may spell them without `..` or `$`
      # (an accident guard, not a parser: a script can always build a path
      # some other way).
      SCRIPT_CLIMB = Regexp.union(
        /\b(?:pardir|dirname|parents?|chdir|getcwd|cwd|pwd|abspath|realpath|normpath|expand_path|absolute_path|
           resolve|rsplit|rpartition|rindex|rfind|lastIndexOf)\b/x,
        /\b(?:os\.path|File)\.split\b/, /\[[^\]\[]*:\s*-/
      )

      # Programs that run a script file (theirs or the dir's) by the words
      # that make them do it ([]: any call): unseen, like a shell's file.
      FILE_RUNNERS = { /\Ag?make\z/ => [], /\Arake\z/ => [], /\A[gmn]?awk\z/ => %w[-f], /\Adeno\z/ => %w[run task],
                       /\A(?:npm|yarn|pnpm|bun)\z/ => %w[run run-script test start exec x] }.freeze

      # What resolving a command's words found: whether one lands in chi's
      # dirs (outside the memories dir, or in its installed bundles), and
      # whether every word resolved or is data (#plain).
      Words = Data.define(:chi, :plain)

      module_function

      # @param approval [Guardrails::ApprovalFacts, Hash, nil] the ask's
      #   approval facts (rule, tool, paths, command, cwd), as built or saved
      # @param targets [Guardrails::Targets, nil] the call's targets, for its
      #   env: (Targets#shell_envs, #redefines_shell?)
      # @return [Boolean] whether System 1 must not answer this ask
      def refuse?(approval, targets: nil)
        approval = Guardrails::ApprovalFacts.from_h(approval)
        return false if approval.nil?
        return true if NEVER_AUTO.include?(approval.rule.to_s)
        # An env: that redefines the shell (BASH_ENV, BASH_FUNC_…) runs what
        # no word of the command says.
        return true if targets&.redefines_shell?

        command = approval.command.to_s
        words = command.empty? ? nil : words(command, cwd: approval.cwd, targets: targets)
        return true if words&.chi
        return true if chi_paths?(approval)
        # The test that makes an ask user_only (ParentApprovals#chi_files?:
        # chi's dirs as the command spells them), minus the memories.
        return true if Guardrails::ParentApprovals.chi_files?(beyond_memories(approval, exempt: exempt?(command, words)))

        command.match?(DEFAULT_STATE_TEXT)
      end

      # Whether a path of the approval lands in chi's dirs (#chi_dirs: its
      # whole state dir too, as a command's words are judged) outside the
      # memories dir, or in its installed bundles.
      def chi_paths?(approval)
        memories = Guardrails::PathResolve.real(MemoryPaths.system_dir)
        bundles = Guardrails::PathResolve.real(MemoryPaths.bundles_dir)
        dirs = chi_dirs
        Array(approval.paths).map(&:to_s).reject(&:empty?).any? do |path|
          Guardrails::PathResolve.reals(path).any? do |real|
            dirs.any? { |dir| Guardrails::PathResolve.within?(real, dir) } && !memory?(real, memories, bundles)
          end
        end
      end

      # The approval's facts without what is in the memories dir (not its
      # installed bundles): the paths under it, and its spellings in the
      # command when +exempt+ (.exempt?).
      def beyond_memories(approval, exempt:)
        memories = Guardrails::PathResolve.real(MemoryPaths.system_dir)
        bundles = Guardrails::PathResolve.real(MemoryPaths.bundles_dir)
        paths = Array(approval.paths).map(&:to_s).reject do |path|
          Guardrails::PathResolve.reals(path).all? { |real| memory?(real, memories, bundles) }
        end
        command = approval.command.to_s
        command = command.gsub(memories_text) { |text| text.include?("/.bundles") ? text : "" } if exempt
        approval.with(paths: paths, command: command)
      end

      # Whether the command's memories text may be taken out: no command,
      # or one whose text shows no climb (CLIMB) and whose words are plain.
      def exempt?(command, words)
        words.nil? || (words.plain && !command.match?(CLIMB))
      end

      # The command's words resolved (ShellPaths::Walk) from +cwd+ (else
      # this process's dir) under each of the call's shell envs: Words.
      def words(command, cwd:, targets:)
        memories = Guardrails::PathResolve.real(MemoryPaths.system_dir)
        bundles = Guardrails::PathResolve.real(MemoryPaths.bundles_dir)
        dirs = chi_dirs
        tokens = Guardrails::ShellLex.lex(command)
        plain = !Guardrails::ShellLex.unterminated?(command) &&
                tokens.none? { |_, value| value.include?(Guardrails::ShellLex::SUBST) }
        chi = false
        commands = Guardrails::ShellLex.simple_commands(tokens)
        pipes = Guardrails::ShellLex.piped_flags(tokens)
        envs = targets ? targets.shell_envs : [[Dir.home, ENV]]
        envs.each do |home, env|
          piped = pipes.dup
          walk = Guardrails::ShellPaths::Walk.new(cwd.to_s.empty? ? Dir.pwd : cwd.to_s, home, env)
          commands.each do |simple|
            # A cd the walk couldn't follow: no later word is data.
            known = !simple.is_a?(Array) || !walk.paths(".").empty?
            runs = simple.is_a?(Array) && runs_script?(simple)
            plain &&= !unseen_script?(simple, piped: simple.is_a?(Array) && piped.shift)
            walk.step(simple).each do |word, path|
              next plain &&= known && data?(word) && !(runs && climbs?(word)) unless path

              chi ||= Guardrails::PathResolve.reals(path).any? do |real|
                dirs.any? { |dir| Guardrails::PathResolve.under?(real, dir) } && !memory?(real, memories, bundles)
              end
            end
          end
        end
        Words.new(chi: chi, plain: plain)
      rescue ArgumentError, EncodingError
        Words.new(chi: false, plain: false)
      end

      # Whether a word the walk couldn't resolve is data rather than a path
      # spelt some other way: a heredoc body, a script or a phrase (spaces,
      # quotes, operators: `python3 -c '…'`, `'- a note'`), or a glob with
      # no `/`. A `$` or `~` left in it is not (CLIMB refuses those anyway).
      def data?(word)
        return true if word == Guardrails::ShellLex::HEREDOC
        return false if word.include?("$") || word.include?("~")
        return true if word.match?(Guardrails::ShellPaths::SCRIPT)

        word.match?(Guardrails::ShellPaths::GLOB) && !word.include?("/")
      end

      # Whether a simple command hands a script to a shell or interpreter
      # (one anywhere in it, find -execdir's too) or has a code option.
      def runs_script?(simple)
        simple.any? do |word|
          Guardrails::PairCommand.runner?(word) || Guardrails::PairCommand::CODE_OPTIONS.include?(word)
        end
      end

      # Whether a simple command runs a script chi can't see: its shell or
      # interpreter (any version's name: python3.12, pypy3, Rscript, tclsh)
      # runs a file or stdin, a pipe into it included whatever its options
      # (Guardrails::PairCommand.script_source), or another program runs a
      # file of the dir it is in (FILE_RUNNERS: make, awk -f, deno run,
      # npm run).
      def unseen_script?(simple, piped: false)
        return false unless simple.is_a?(Array)
        return true if %i[file stdin].include?(Guardrails::PairCommand.script_source(simple, piped: piped))

        simple.each_with_index.any? do |word, i|
          next false if word.include?("\0")

          verbs = FILE_RUNNERS.find { |pattern, _| Guardrails::ShellLex.program_name(word).match?(pattern) }&.last
          verbs && (verbs.empty? || simple[(i + 1)..].intersect?(verbs))
        end
      end

      # Whether a script word, its memories text aside, climbs (SCRIPT_CLIMB).
      def climbs?(word)
        word.match?(Guardrails::ShellPaths::SCRIPT) && word.gsub(memories_text, "").match?(SCRIPT_CLIMB)
      end

      # chi's own dirs (ParentApprovals.chi_dirs) and its whole state dir
      # (DEFAULT_STATE_TEXT's), resolved (Guardrails::ChiDirs.self_protect).
      def chi_dirs = Guardrails::ChiDirs.self_protect

      # Whether +real+ is in the memories dir and not in its installed bundles.
      def memory?(real, memories, bundles)
        Guardrails::PathResolve.within?(real, memories) && !Guardrails::PathResolve.within?(real, bundles)
      end

      # The memories dir as a command spells it: the default
      # `.config/samagotchi/memories`, or this process's own path, with the
      # rest of that shell word.
      def memories_text
        dir = ConfigFile.config_dir
        prefixes = [".config/samagotchi", dir, Guardrails::PathResolve.real(dir)]
                   .map { |prefix| Regexp.escape(prefix.to_s.chomp("/")) }.uniq
        word = WORD_END.sub("[", "[^")
        Regexp.new("(?:#{prefixes.join("|")})/memories(?=/|#{WORD_END}|\\z)(?:/#{word}*)?")
      end
    end
  end
end
