# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"
require "samagotchi/testing"

RSpec.describe Samagotchi::Testing::Sandbox do
  it "points chi's folders, HOME, git and the peer CLIs at a temp root, clears SAMAGOTCHI_*, and puts ENV back" do
    before = ENV.to_h
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "mine") do
      outside = ENV.to_h
      described_class.with do |sandbox|
        root = sandbox.root
        expect(described_class.current).to be(sandbox)
        expect(ENV.values_at("HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "GIT_CONFIG_GLOBAL"))
          .to all(start_with(root))
        expect(ENV.values_at("GIT_CONFIG_NOSYSTEM", "SAMAGOTCHI_KEYCHAIN", "SAMAGOTCHI_ENV")).to eq(%w[1 off test])
        expect(ENV).not_to have_key("SAMAGOTCHI_DEFAULT_MODEL")
        expect(sandbox.state_dir).to eq(File.join(root, "state", "samagotchi"))
        expect(File.directory?(sandbox.work_dir)).to be true

        path = sandbox.config("bundles" => { "x" => { every: 3 } })
        expect(YAML.safe_load_file(path)).to eq("bundles" => { "x" => { "every" => 3 } })
        expect(Samagotchi::Config.get("default.model")).to be_nil
      end
      expect(ENV.to_h).to eq(outside)
    end
    expect(ENV.to_h).to eq(before)
    expect(described_class.current).to be_nil
  end

  it "puts ENV back and removes its root when entering fails halfway" do
    before = ENV.to_h
    roots = []
    allow(Dir).to(receive(:mktmpdir).and_wrap_original { |make, *args| make.call(*args).tap { |root| roots << root } })
    allow(File).to receive(:write).and_call_original
    allow(File).to receive(:write).with(end_with("gitconfig"), "").and_raise(Errno::ENOSPC)

    expect { described_class.with { raise "not reached" } }.to raise_error(Errno::ENOSPC)

    # The keys only: a failure must not print the environment's values.
    expect(ENV.keys.select { |key| ENV[key] != before[key] } | (before.keys - ENV.keys)).to eq([])
    expect(described_class.current).to be_nil
    expect(roots.size).to eq(1)
    expect(File).not_to exist(roots.first)
  end

  it "points the data and cache homes at the temp root too, and puts them back" do
    with_env("XDG_DATA_HOME" => "/outside/data", "XDG_CACHE_HOME" => "/outside/cache") do
      described_class.with do |sandbox|
        expect(ENV.fetch("XDG_DATA_HOME")).to eq(File.join(sandbox.root, "data"))
        expect(ENV.fetch("XDG_CACHE_HOME")).to eq(File.join(sandbox.root, "cache"))
        expect(File.directory?(ENV.fetch("XDG_DATA_HOME"))).to be true
        expect(File.directory?(ENV.fetch("XDG_CACHE_HOME"))).to be true
      end
      expect(ENV.values_at("XDG_DATA_HOME", "XDG_CACHE_HOME")).to eq(%w[/outside/data /outside/cache])
    end
  end

  it "writes memories as memory_write does, in the system scope or a checkout's project scope" do
    described_class.with do |sandbox|
      system = sandbox.write_memory("skill_a", "# A\n", description: "does a")
      expect(system).to eq(File.join(sandbox.memory_dir, "skill_a.md"))
      expect(File.read(system)).to eq("# A\n")
      expect(File.read(File.join(sandbox.memory_dir, "index.md"))).to match(/^- \*\*skill_a\*\* · system · .* — does a$/)

      project = sandbox.write_memory("notes", "n\n", scope: "project", cwd: sandbox.work_dir, source: "team")
      expect(project).to eq(File.join(sandbox.memory_dir("project", cwd: sandbox.work_dir), "notes.md"))
      expect(project).to start_with(sandbox.root)
      expect(File.read(File.join(File.dirname(project), "index.md"))).to include("from team")
      expect(Dir.pwd).not_to eq(sandbox.work_dir)
      expect { sandbox.write_memory("bad,name", "x") }.to raise_error(ArgumentError, /no commas/)
    end
  end

  it "lists the model notes chi loads for a model id, matched on the id or its key, system scope first" do
    described_class.with do |sandbox|
      dir = sandbox.memory_dir
      File.write(File.join(dir, "model_notes_v4.md"), "models: *deepseek-v4*\nAct early.\n")
      File.write(File.join(dir, "model_notes_keyed.md"), "models: deepseek-deepseek-v4-1-flash\nKeyed.\n")
      File.write(File.join(dir, "model_notes_tiny.md"), "models: small\nBe brief.\n")
      project = sandbox.memory_dir("project", cwd: sandbox.work_dir)
      File.write(File.join(project, "model_notes_v4.md"), "models: *DeepSeek-V4*\nProject habit.\n")

      notes = sandbox.model_notes_for("deepseek/deepseek-v4.1-flash", small: false)
      expect(notes.map(&:name)).to eq(%w[model_notes_keyed model_notes_v4])
      expect(notes.map(&:scope)).to eq(%w[system system])
      expect(notes.last).to have_attributes(body: "Act early.", chars: 10)

      in_project = sandbox.model_notes_for("deepseek/deepseek-v4.1-flash", small: false, cwd: sandbox.work_dir)
      expect(in_project.map { |note| [note.name, note.scope] })
        .to eq([%w[model_notes_keyed system], %w[model_notes_v4 system], %w[model_notes_v4 project]])
      expect(sandbox.model_notes_for("deepseek-ai/DeepSeek-R1-Distill-Qwen-32B", small: true).map(&:name))
        .to eq(%w[model_notes_tiny])
      # nil: chi's own rule (auto: 35B-A3B is small by its active size).
      expect(sandbox.model_notes_for("qwen/qwen3.6-35b-a3b").map(&:name)).to eq(%w[model_notes_tiny])
      expect(sandbox.model_notes_for("claude-opus-5-5")).to eq([])
      expect(sandbox.model_note_limits).to eq(note: Samagotchi::ModelNotes::NOTE_LIMIT,
                                              total: Samagotchi::ModelNotes::TOTAL_LIMIT)
    end
  end

  it "makes a repository with two linked worktrees and a plain folder, once" do
    described_class.with do |sandbox|
      folders = sandbox.worktrees
      expect(folders.to_h.values).to all(start_with(File.join(sandbox.root, "projects/")))
      tops = [folders.main, folders.one, folders.two].map { |dir| `git -C #{dir} rev-parse --show-toplevel --abbrev-ref HEAD`.split("\n") }
      expect(tops).to eq([[folders.main, "main"], [folders.one, "fix-a"], [folders.two, "fix-b"]])
      projects = folders.to_h.transform_values { |dir| Samagotchi::Plugin::Project.for(dir).root }
      expect(projects).to eq(main: folders.main, one: folders.main, two: folders.main, plain: nil)
      expect(sandbox.worktrees).to be(folders)
    end
  end

  it "puts fake commands first on PATH, a body replaced in place" do
    described_class.with do |sandbox|
      path = sandbox.fake_executable("gh", "echo one \"$@\"")
      expect(path).to eq(File.join(sandbox.bin_dir, "gh"))
      expect(`gh x`).to eq("one x\n")
      sandbox.fake_executable("gh", "echo two")
      expect(`gh`).to eq("two\n")
    end
  end

  it "saves a session a bundle's ctx reads, a delegate child of another too" do
    described_class.with do |sandbox|
      id = sandbox.save_session
      saved = Samagotchi::Session.load(id)
      expect([saved.working_directory, saved.delegate?]).to eq([sandbox.work_dir, false])
      expect(Samagotchi::Session.session_file(id)).to start_with(sandbox.root)

      child = Samagotchi::Session.load(sandbox.save_session(cwd: sandbox.bin_dir, parent: id))
      expect([child.working_directory, child.parent_id, child.delegate?]).to eq([sandbox.bin_dir, id, true])
    end
  end

  it "reads the records ctx.log wrote to its own log, one event's when named" do
    described_class.with do |sandbox|
      expect(sandbox.log_records).to eq([])
      log = Samagotchi::Plugin::Context::Logger.new("mine")
      log.info(:looked, ms: 12, why: "two words")
      log.warn("odd", value: "x")
      log.debug(:hidden)

      expect(sandbox.log_records.map { |record| [record.level, record.event] }).to eq([%w[INFO looked], %w[WARN odd]])
      expect(sandbox.log_records(:looked).map(&:fields)).to eq([{ "bundle" => "mine", "ms" => "12", "why" => "two words" }])
    end
  end

  it "puts this chi first on PATH, running on the sandbox's state" do
    described_class.with do |sandbox|
      id = sandbox.save_session
      expect(sandbox.chi_executable).to eq(File.join(sandbox.bin_dir, "chi"))
      expect(`chi --version`).to include(Samagotchi::VERSION)
      expect(`chi peer pair echo #{id} --address there`).to start_with("#{id[0, 8]}  paired with Echo")
    end
  end

  it "nests: the inner one's leave brings the outer one back" do
    described_class.with do |outer|
      described_class.with { |inner| expect(ENV.fetch("HOME")).to start_with(inner.root) }
      expect(described_class.current).to be(outer)
      expect(ENV.fetch("HOME")).to start_with(outer.root)
    end
  end

  # The kit's load budget: no Engine, and well under chi's whole tree (a
  # clean process, so the suite's own requires don't count). Only files
  # under this lib/ count: on CI the checkout is .../samagotchi/samagotchi/
  # and bundler-cache's vendor/bundle sits inside it, so a path match would
  # count gem files too.
  # (The kit's Gate takes a TurnContext: turn_context.rb and llm/turn_settings.rb.)
  # (ReplyWait reads liveness through reply_wait/liveness.rb.)
  # (Merger reads a memory's FileState and FileActions: file_state.rb, file_actions.rb.)
  # (SessionPaths, SessionField: Session's leaves.)
  # (The schedule tools require Schedules inside their call, not at load: a
  #  session that never touches a schedule does not pull the session lifecycle
  #  into the kit. Budget 310 — 293 loaded with Compat and ApprovalUse, 294 with ToolNames
  #  (tool_names.rb, the built-ins' names the tool classes read), 297 with TaskRuntime's
  #  code split into spawn_env.rb, task_files.rb and task_transcript.rb (the same code, in
  #  three more files), 298 with SessionCommandCatalog (session_command_catalog.rb, which
  #  session_commands requires), 300 with PromptPart (prompt_part.rb, a session field's
  #  value object), 310 with Utf8Scrub (llm/utf8_scrub.rb, the request view's raw-bytes
  #  pass) and FailureLine (failure_line.rb, a failed turn's line and UserError, which
  #  TurnFlow, ImageStore and ModelProfile read), plus a one-file margin (under 312: up to 311).
  #  At 311 since served-model Phase 2 (2026-11-29): the margin is used up; the next file needs a
  #  split or a lazy require, as SystemOne::HttpBackend's ConfigFile::SERVED_WORD and IdleTarget's
  #  HostRegistry#served? avoid served_ref.rb. 312 with BackgroundThread (background_thread.rb, the
  #  shared helper every long-lived loop starts through since bg-threads P1, 2026-12-07; requires
  #  log.rb and stdlib json, with log.rb already loaded by the kit). Budget 313 plus a one-file
  #  margin (under 314: up to 313). 314 with MemoryBundle::SourceFiles (source_files.rb, the
  #  plugin file checks the install and a plugin trial share since hot reload B1, 2026-12-12;
  #  requires only bundle_manifest.rb, already loaded by the kit). 316 with ToolFound
  #  (tool_found.rb, the plugin API's per-call ctx.found slot since found-by P1, 2026-12-15;
  #  requires only log.rb, already loaded by the kit). Budget 317 plus a one-file margin
  #  (under 318: up to 317). 318 with Hooks::Payloads (hooks/payloads.rb, the hook events'
  #  builders since 2026-12-24; requires nothing): under 319, the margin used up.
  #  320 with LLM::ControlTokens and LLM::LlamaServer (llm/control_tokens.rb, llm/llama_server.rb,
  #  the OpenAI adapter's guard for llama.cpp since 2026-12-25; stdlib json, log.rb): under 321,
  #  no margin.
  #  323 with SessionBundles, MutedMemories and Config::OnDemand (session_bundles.rb,
  #  muted_memories.rb, config/on_demand.rb: which bundles are out of a session, since
  #  2026-12-29; small, over files the kit loads): under 324.
  #  324 with StartingMarker (starting_marker.rb, a reply wait's look for a worker on its
  #  way since 2026-12-30; stdlib json, over session.rb and atomic_file.rb): under 325.
  #  326 with ListProjects (list_projects.rb and its project/session requires): under 327.
  #  327 with ProjectMemory (project_memory.rb): under 328.
  #  328 with Forward (forward.rb; its backend loads on the first call): under 329.
  #  329 with ContinueLine (continue_line.rb: /continue's words, no requires): under 330.
  it "requires no Engine with the kit, in under 330 chi files" do
    lib = File.expand_path("../../../lib", __dir__)
    script = 'lib = ARGV.fetch(0); require "samagotchi/testing"; ' \
             'print [$LOADED_FEATURES.count { |f| f.start_with?(lib + "/samagotchi/") }, ' \
             'defined?(Samagotchi::Engine).inspect].join(" ")'
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script, lib)
    expect(status).to be_success, err
    count, engine = out.split
    expect(engine).to eq("nil")
    expect(Integer(count)).to be < 330
  end
end
