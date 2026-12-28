# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"
require_relative "../log"
require_relative "../paths"
require_relative "../sandbox_layout"
require_relative "fake_executable"
require_relative "../git_env"

module Samagotchi
  module Testing
    # The environment a bundle test runs in: temp config, state, data and cache
    # homes (config.yml, memories, ctx.data_dir, the debug log), HOME and the peer
    # CLIs' folders, git without the user's config or an inherited repo (GitEnv), no Keychain, none of
    # the user's SAMAGOTCHI_* settings, a bin/ first on PATH for fake
    # commands. ENV is put back on #leave.
    #
    #   Samagotchi::Testing::Sandbox.with { |sandbox| sandbox.config("bundles" => {…}) … }
    #   sandbox = Samagotchi::Testing::Sandbox.enter   # … sandbox.leave
    class Sandbox
      # The environment switches a run of the test keeps (as the suite does).
      KEPT = %w[SAMAGOTCHI_LOG_STRICT].freeze

      class << self
        # The sandbox entered last and not left yet (Bundle.load uses it).
        # @return [Sandbox, nil]
        attr_accessor :current

        # @return [Sandbox] entered
        def enter = new.tap(&:enter)

        # Run the block in a new sandbox, left after it.
        # @yieldparam sandbox [Sandbox]
        def with
          sandbox = enter
          yield sandbox
        ensure
          sandbox&.leave
        end

        # +value+ with every Hash key a String, as config.yml and a
        # handler's args read (Bundle uses it too).
        # @api private
        def stringify(value)
          case value
          when Hash then value.to_h { |key, item| [key.to_s, stringify(item)] }
          when Array then value.map { |item| stringify(item) }
          else value
          end
        end
      end

      # @return [String] the temp folder holding everything
      attr_reader :root

      def initialize
        @root = nil
        @saved = nil
        @outer = nil
        @worktrees = nil
      end

      # Point ENV at fresh temp folders (and remember the previous ENV).
      # @return [self]
      def enter
        raise ArgumentError, "the sandbox was entered already" if @root

        layout = SandboxLayout.create("chi-bundle-test-", extra: %w[data cache home bin])
        begin
          @root = layout.root
          @saved = ENV.to_h
          @outer = Sandbox.current
          point_env(layout)
        rescue Exception # rubocop:disable Lint/RescueException -- put ENV back, whatever failed
          leave
          raise
        end
        self
      end

      # Put ENV back as it was and remove the temp folders.
      def leave
        return unless @root

        ENV.replace(@saved) if @saved
        Log.reset!
        FileUtils.rm_rf(@root)
        Sandbox.current = @outer
        @root = @saved = @outer = @worktrees = nil
      end

      # Write config.yml (what Config.get reads): a Hash or YAML text.
      # @return [String] its path
      def config(data)
        SandboxLayout.new(@root).write_config(data.is_a?(String) ? data : stringify(data), config_home: Paths.config_home)
      end

      # @return [String] $XDG_STATE_HOME/samagotchi (ctx.data_dir's parent)
      def state_dir = Paths.state_dir

      # @return [String] bundle +name+'s ctx.data_dir (a page's
      #   runtime.data_dir); only the path, nothing is made
      def data_dir(name) = Paths.plugin_data_dir(name)

      # A saved session of the sandbox's state, as a worker has one before its
      # first turn: what ctx.context, ctx.peers, ctx.delegate? and `chi …
      # <id>` read. Load the bundle for it with host: { session_id: id }.
      # @param cwd [String] its folder
      # @param parent [String, nil] the session it is a delegate child of
      # @return [String] its id
      def save_session(cwd: work_dir, parent: nil)
        require_relative "../session"
        session = Session.new_session(mode: "assist", model_name: "test:model", working_directory: cwd, parent_id: parent,
                                      delegate: !parent.nil?)
        session.save
        session.id
      end

      # The records of the sandbox's log (ctx.log's, and chi's own), oldest
      # first, from the level config.yml's log.level lets through (info).
      # @param event [String, Symbol, nil] only this event's
      # @return [Array<LogLine::Record>] #level ("WARN"), #event and #fields
      #   (Strings, as written: { "bundle" => "mine", "ms" => "12" })
      def log_records(event = nil)
        path = Log.path
        return [] unless path && File.file?(path)

        records = File.open(path, "rb") { |io| LogLine.each_record(io).to_a }
        event ? records.select { |record| record.event == event.to_s } : records
      end

      # A memory scope's folder ("system", or "project" for the checkout
      # at +cwd+), as chi's memory tools and bundles find it; created.
      # @return [String]
      def memory_dir(scope = "system", cwd: Dir.pwd)
        require_relative "../memory_paths"
        MemoryPaths.scope_dir!(scope, cwd: cwd).tap { |dir| FileUtils.mkdir_p(dir) }
      end

      # Write a memory as memory_write does (the file and its index line,
      # with +description+), for the checkout at +cwd+ (the project scope's;
      # default the process's own); +source+ marks the line as a bundle's
      # ("· from <source>"), as an install writes it.
      # @return [String] the memory's path
      # @raise [ArgumentError] what memory_write refused
      def write_memory(name, content, scope: "system", description: nil, source: nil, cwd: nil)
        require_relative "../tools/memory"
        require_relative "../memory_index/updater"
        in_dir(cwd) do
          result = Tools::MemoryWrite.call(content, path: name, scope: scope, description: description)
          raise ArgumentError, result if result.start_with?("Error")

          MemoryIndex::Updater.update_index(scope, name, content.bytesize, description, source: source) if source
        end
        File.join(memory_dir(scope, cwd: cwd || Dir.pwd), "#{name}.md")
      end

      # The model notes chi loads into the prompt for +model_id+ (the bare
      # id, no host prefix: `deepseek/deepseek-v4.1-flash`), from this
      # sandbox's memories (the system scope's, then the project scope's for
      # the checkout at +cwd+), matched as chi matches them: each `models:`
      # glob against the id and its model key.
      # @param small [Boolean, nil] whether the model counts as a small one
      #   for a `small` entry; nil: chi's own rule (guardrails.small_models)
      # @return [Array<#name, #scope, #chars, #body>] the notes in prompt
      #   order (`.map(&:name)` for the names); none: []
      def model_notes_for(model_id, small: nil, cwd: nil)
        require_relative "../model_notes"
        require_relative "../model_overlay"
        small_check = small.nil? ? nil : -> { small }
        in_dir(cwd) do
          ModelNotes.for(name: model_id, key: ModelOverlay.key_for(model_id), small: small_check, warn: false)
        end
      end

      # The sizes chi warns over (it still loads the notes): one note's
      # body (+:note+) and all of a model's notes (+:total+), in chars.
      # @return [Hash{Symbol => Integer}]
      def model_note_limits
        require_relative "../model_notes"
        { note: ModelNotes::NOTE_LIMIT, total: ModelNotes::TOTAL_LIMIT }
      end

      # @return [String] a temp folder for the session's cwd
      def work_dir = File.join(@root, "work")

      # The folders of #worktrees: +main+ (a repository's main checkout),
      # +one+ and +two+ (its linked worktrees, each on a branch of its own)
      # and +plain+ (a folder in no project).
      Worktrees = Data.define(:main, :one, :two, :plain)

      # A real git repository with two linked worktrees, and a plain folder,
      # made once per sandbox: what a bundle learned in +one+, a session in
      # +two+ should know, and one in +plain+ shouldn't. Load the bundle for
      # each with host: { cwd: sandbox.worktrees.one }.
      # @return [Worktrees]
      def worktrees
        @worktrees ||= begin
          dir = File.join(@root, "projects")
          folders = Worktrees.new(*%w[app app-fix-a app-fix-b notes].map { |name| File.join(dir, name) })
          FileUtils.mkdir_p([folders.main, folders.plain])
          git(folders.main, "init", "-q", "-b", "main")
          git(folders.main, "-c", "user.name=Kit", "-c", "user.email=kit@example.com", "commit", "-q", "--allow-empty", "-m", "first")
          { "fix-a" => folders.one, "fix-b" => folders.two }.each { |branch, folder| git(folders.main, "worktree", "add", "-q", "-b", branch, folder) }
          folders
        end
      end

      # @return [String] the folder first on PATH (#fake_executable's)
      def bin_dir = File.join(@root, "bin")

      # A command +name+ first on PATH that runs +body+ (sh) with its
      # arguments; again for the same name replaces the body.
      # @return [String] its path
      def fake_executable(name, body) = FakeExecutable.write(bin_dir, name, body)

      # The chi whose library runs this test as the command `chi`, first on
      # PATH, on this Ruby: for a bundle's script that calls it. It boots a
      # Ruby per call; a script's own branches are cheaper on a
      # #fake_executable.
      # @return [String] its path
      def chi_executable
        fake_executable("chi", %(exec '#{RbConfig.ruby}' '#{File.expand_path("../../../bin/chi", __dir__)}' "$@"))
      end

      private

      # ENV at +layout+'s folders, none of the SAMAGOTCHI_* settings but KEPT.
      def point_env(layout)
        ENV.each_key.select { |key| key.start_with?("SAMAGOTCHI_") && !KEPT.include?(key) }.each { |key| ENV.delete(key) }
        GitEnv.clear(ENV)
        File.write(File.join(@root, "gitconfig"), "")
        ENV.update(
          **layout.env,
          "HOME" => File.join(@root, "home"),
          "XDG_DATA_HOME" => File.join(@root, "data"),
          "XDG_CACHE_HOME" => File.join(@root, "cache"),
          "CLAUDE_CONFIG_DIR" => File.join(@root, "home", ".claude"),
          "CODEX_HOME" => File.join(@root, "home", ".codex"),
          "GIT_CONFIG_GLOBAL" => File.join(@root, "gitconfig"),
          "GIT_CONFIG_NOSYSTEM" => "1",
          "SAMAGOTCHI_KEYCHAIN" => "off",
          "SAMAGOTCHI_ENV" => "test",
          "PATH" => [bin_dir, ENV.fetch("PATH", nil)].compact.join(File::PATH_SEPARATOR)
        )
        # The log resolves its file from the (now temp) state home.
        Log.reset!
        Sandbox.current = self
      end

      # Run git in +dir+; its own words when it fails.
      def git(dir, *args)
        output, status = Open3.capture2e("git", "-C", dir, *args)
        raise "git #{args.join(" ")}: #{output.strip}" unless status.success?
      end

      # Run the block with +dir+ as the process's cwd (the memory tools
      # read the project from it); nil: as it is.
      def in_dir(dir, &)
        return yield if dir.nil? || File.expand_path(dir) == Dir.pwd

        Dir.chdir(dir, &)
      end

      def stringify(value) = Sandbox.stringify(value)
    end
  end
end
