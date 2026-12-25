# frozen_string_literal: true

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/memory_bundle/installer"
require "tmpdir"
require "support/thinking_off"
require "support/test_backend"

RSpec.describe Samagotchi::Engine do
  include_context "thinking off"

  around do |example|
    original_model = ENV["SAMAGOTCHI_DEFAULT_MODEL"]
    original_skip = ENV["SAMAGOTCHI_SKIP_AGENTS_MD"]
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    ENV.delete("SAMAGOTCHI_SKIP_AGENTS_MD")
    example.run
    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original_model
    ENV["SAMAGOTCHI_SKIP_AGENTS_MD"] = original_skip
  end

  let(:client) { test_client }
  let(:backend) { test_backend }

  def build_engine(**overrides)
    test_engine(backend, client: client, **overrides)
  end

  def make_session
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
  end

  describe "system prompt construction" do
    before do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    end

    it "builds a system prompt that identifies the assistant and embeds tool declarations" do
      engine = build_engine(profile: "gemma4")
      prompt = engine.system_prompt
      expect(prompt).to include("You are Chi")
      expect(prompt).to include("declaration:execute")
      expect(prompt).to include("declaration:web_fetch")
    end

    it "exposes the same base prompt via the class helper" do
      helper = described_class.system_prompt_for("gemma4")
      engine = build_engine(profile: "gemma4")
      expect(helper).to eq(engine.assist_system_prompt)
    end

    it "includes rg guidance in the system prompt when rg is available" do
      engine = build_engine(profile: "gemma4")
      allow(engine.instance_variable_get(:@prompt_builder)).to receive(:rg_available?).and_return(true)
      expect(engine.system_prompt).to include("prefer `rg` (ripgrep) over `grep`")
    end

    it "omits rg guidance from the system prompt when rg is not available" do
      engine = build_engine(profile: "gemma4")
      allow(engine.instance_variable_get(:@prompt_builder)).to receive(:rg_available?).and_return(false)
      expect(engine.system_prompt).not_to include("prefer `rg` (ripgrep) over `grep`")
    end

    it "names the attached session id so the agent can tell the user how to resume" do
      engine = build_engine(profile: "gemma4")
      expect(engine.system_prompt).not_to include("Current session id:")

      session = make_session
      engine.session = session
      prompt = engine.instance_variable_get(:@prompt_builder).then { |b| b.send(:system_prompt_with_index, b.base) }
      expect(prompt).to include("Current session id: #{session.id} (resume later with `chi --resume #{session.id}`)")
      expect(prompt).to include("My debug log: #{Samagotchi::LogPath.resolve} (one record per line; this session's carry sid=#{session.id[0, 8]})")
    end

    it "tells a delegated session which session reads its reply" do
      engine = build_engine(profile: "gemma4")
      session = make_session
      engine.session = session
      plain = engine.instance_variable_get(:@prompt_builder).then { |b| b.send(:system_prompt_with_index, b.base) }
      expect(plain).not_to include("Delegated by session")

      session.parent_id = "parent-1234"
      prompt = engine.instance_variable_get(:@prompt_builder).then { |b| b.send(:system_prompt_with_index, b.base) }
      expect(prompt).to include("Current session id: #{session.id} (resume later with `chi --resume #{session.id}`)")
      expect(prompt).to match(/^Delegated by session parent-1234: it reads your final reply; reach it with send_note\./)
    end
  end

  describe "bundle needs in the system prompt's index" do
    around do |example|
      Dir.mktmpdir do |tmp|
        with_env("PATH" => ENV["PATH"]) { with_config_home(tmp) { example.run } }
      end
    end

    it "marks a bundle memory's index line when a need isn't on the worker's PATH" do
      fixture = File.expand_path("fixtures/sample_needs_bundle", __dir__)
      Samagotchi::MemoryBundle::Installer.new(source: fixture, name: "sample-needs", scope: "system").run
      ENV["PATH"] = "/usr/bin:/bin"

      prompt = build_engine(profile: "gemma4").instance_variable_get(:@prompt_builder).send(:system_prompt_with_index, "base")
      expect(prompt).to match(/^- \*\*gh_helper\*\* · system · .* \[needs chi-surely-missing-cmd: not found on PATH\]$/)
    end
  end

  describe "project location in the system prompt" do
    before do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
      git("init", "-q", repo)
      git("-C", repo, "commit", "-q", "--allow-empty", "-m", "init")
    end

    around do |example|
      Dir.mktmpdir { |tmp| @tmp = File.realpath(tmp); example.run }
    end

    def git(*args)
      system("git", "-c", "user.name=x", "-c", "user.email=x@x", "-c", "init.defaultBranch=main", *args,
             exception: true, out: File::NULL, err: File::NULL)
    end

    def project_prompt_in(dir)
      Dir.chdir(dir) { build_engine(profile: "gemma4").system_prompt }
    end

    let(:repo) { File.join(@tmp, "repo") }

    it "in a linked worktree says to work only there and never names the main checkout; memories stay the repository's" do
      tree = File.join(@tmp, "repo-flip")
      git("-C", repo, "worktree", "add", "-q", "-b", "flip", tree)
      folder = Dir.chdir(repo) { Samagotchi::Tools::MemoryRead.memories_dir("project") }

      prompt = project_prompt_in(tree)
      expect(prompt).to include(<<~TEXT.chomp)
        Current working directory:
        #{tree}
        This checkout (the project's files; its commands run here):
        #{tree}
        This checkout is a linked git worktree: read, edit, run and commit only in it, never in the repository's other checkouts.
        Home directory: #{Dir.home} (write it as ~ or $HOME in commands and paths)
        Project memories folder (your notes about the project, not its files; never work or run commands there):
        #{folder}
      TEXT
      expect(prompt).not_to include("#{repo}\n")
      expect(prompt).not_to include("Project root")
    end

    it "in a subfolder of a linked worktree names that worktree's top, not the main checkout" do
      tree = File.join(@tmp, "repo-flip")
      git("-C", repo, "worktree", "add", "-q", "-b", "flip", tree)
      sub = File.join(tree, "lib")
      FileUtils.mkdir_p(sub)

      prompt = project_prompt_in(sub)
      expect(prompt).to include("Current working directory:\n#{sub}\nTop of this checkout (where the project's commands run " \
                                "from; stay inside it):\n#{tree}\nThis checkout is a linked git worktree")
      expect(prompt).not_to include("#{repo}\n")
    end

    it "in a subfolder of the main checkout names its top, with no worktree line" do
      sub = File.join(repo, "lib")
      FileUtils.mkdir_p(sub)

      prompt = project_prompt_in(sub)
      expect(prompt).to include("Current working directory:\n#{sub}\nTop of this checkout (where the project's commands run " \
                                "from; stay inside it):\n#{repo}\nHome directory:")
      expect(prompt).not_to include("linked git worktree")
    end

    it "names the checkout at the repository root too, and labels the memories folder as notes, not the project" do
      prompt = project_prompt_in(repo)
      expect(prompt).to include("Current working directory:\n#{repo}\nThis checkout (the project's files; its commands run here):\n#{repo}\n" \
                                "Home directory: #{Dir.home} (write it as ~ or $HOME in commands and paths)\n" \
                                "Project memories folder (your notes about the project, not its files; never work or run commands there):\n")
      expect(prompt).not_to include("Top of this checkout")
    end

    it "names no checkout outside a repository" do
      outside = File.join(@tmp, "plain")
      FileUtils.mkdir_p(outside)
      expect(project_prompt_in(outside)).to include("Current working directory:\n#{outside}\nHome directory:")
    end

    it "names the home directory once, with the advice to write it as ~ or $HOME" do
      allow(Dir).to receive(:home).and_return("/home/jdoe")
      prompt = project_prompt_in(repo)
      expect(prompt.scan("Home directory:").size).to eq(1)
      expect(prompt).to include("Home directory: /home/jdoe (write it as ~ or $HOME in commands and paths)")
    end

    it "shortens a memories folder under the home directory with ~" do
      allow(Samagotchi::Tools::MemoryRead).to receive(:memories_dir).and_call_original
      allow(Samagotchi::Tools::MemoryRead).to receive(:memories_dir).with("project")
        .and_return(File.join(Dir.home, ".config", "samagotchi", "memories", "projects", "repo_abc"))
      expect(project_prompt_in(repo))
        .to include("Project memories folder (your notes about the project, not its files; never work or run commands there):\n~/.config/samagotchi/memories/projects/repo_abc")
    end

    it "points the memory convention at the shown folder instead of a path pattern" do
      prompt = project_prompt_in(repo)
      expect(prompt).to include("Project scope: one folder per project (a git repository, shared by its worktrees and " \
                                "subdirectories, or a folder marked by `chi project init` and its subfolders; its path " \
                                "is on the \"Project memories folder\" line below)")
      expect(prompt).not_to include("<name>_<hash>")
    end
  end

  describe "memory injection" do
    before do
      allow(Samagotchi::ConfigFile).to receive(:preloaded_memories).and_return([])
    end

    it "injects requested memories into the system prompt" do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call) do |name, scope: nil, **_overlay_keys|
        name.to_s.empty? ? "" : "BODY-#{name}"
      end
      engine = build_engine(profile: "gemma4", memories: ["my_note"])
      prompt = engine.system_prompt
      expect(prompt).to include("memory name: my_note")
      expect(prompt).to include("BODY-my_note")
    end

    it "returns no explicit memory section when no memories are requested" do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
      engine = build_engine(profile: "gemma4")
      expect(engine.instance_variable_get(:@prompt_builder).send(:explicit_memory_section)).to be_nil
    end

    it "merges the config.yml memories baseline with the --memory list (config first, deduped)" do
      allow(Samagotchi::ConfigFile).to receive(:preloaded_memories).and_return(%w[baseline_a baseline_b])
      allow(Samagotchi::Tools::MemoryRead).to receive(:call) do |name, scope: nil, **_overlay_keys|
        name.to_s.empty? ? "" : "BODY-#{name}"
      end
      engine = build_engine(profile: "gemma4", memories: ["baseline_b, cli_only"])

      expect(engine.instance_variable_get(:@prompt_builder).requested_memories).to eq(%w[baseline_a baseline_b cli_only])

      prompt = engine.system_prompt
      expect(prompt).to include("memory name: baseline_a")
      expect(prompt).to include("memory name: cli_only")
      expect(prompt.scan("memory name: baseline_b").size).to eq(1)
    end

    it "names where a memory that can't be loaded came from: config memories: or --memory" do
      allow(Samagotchi::ConfigFile).to receive(:preloaded_memories).and_return(%w[gone_config])
      allow(Samagotchi::Tools::MemoryRead).to receive(:call) do |name, scope: nil, **_overlay_keys|
        name.to_s.empty? ? "" : "Error: memory '#{name}' not found"
      end
      echoes = []
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      allow(Samagotchi::Log).to receive(:warn).with(:memory, "preload_failed", anything) { |*, **fields| echoes << fields[:echo] }
      engine = build_engine(profile: "gemma4", memories: ["gone_cli"])
      engine.system_prompt

      expect(echoes).to eq([
        "Warning: memory 'gone_config' (from config memories:) could not be loaded (Error: memory 'gone_config' not found)",
        "Warning: --memory 'gone_cli' could not be loaded (Error: memory 'gone_cli' not found)"
      ])
    end

    it "uses only the config baseline when --memory is not given" do
      allow(Samagotchi::ConfigFile).to receive(:preloaded_memories).and_return(%w[only_from_config])
      allow(Samagotchi::Tools::MemoryRead).to receive(:call) do |name, scope: nil, **_overlay_keys|
        name.to_s.empty? ? "" : "BODY-#{name}"
      end
      engine = build_engine(profile: "gemma4")

      expect(engine.instance_variable_get(:@prompt_builder).requested_memories).to eq(%w[only_from_config])
      expect(engine.system_prompt).to include("memory name: only_from_config")
    end
  end

  describe "#run_turn" do
    def seed_verify_source(session, turn_id, answer: "**the claim**")
      session.messages = [{ role: "user", content: "source turn", turn_id: turn_id }, { role: "model", content: answer }]
    end

    let(:result) do
      Samagotchi::LLM::ModelResult.new(
        text: "hello back",
        conversation: [{ role: "user", content: "hi" }, { role: "model", content: "hello back" }],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: []
      )
    end

    before do
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    end

    it "returns the kernel Result and updates the session" do
      allow(backend).to receive(:complete).and_return(result)
      session = make_session
      engine = build_engine(profile: "gemma4")

      returned = engine.run_turn(session, "hi")

      expect(returned).to be_a(Samagotchi::LLM::ModelResult)
      expect(returned.conversation).to eq(result.conversation)
      expect(session.last_prompt).to eq("hi")
      expect(session.messages).to eq(result.conversation)
    end

    it "stores the turn origin's client id on the opening user message" do
      allow(backend).to receive(:complete) do |messages:, **|
        Samagotchi::LLM::ModelResult.new(text: "hello back", conversation: messages + [{ role: "model", content: "hello back" }])
      end
      session = make_session
      engine = build_engine(profile: "gemma4")

      engine.run_turn(session, "from the agent", origin: { client_id: "agent:claude" })

      expect(session.messages.find { |message| message[:role] == "user" }).to include(client_id: "agent:claude")
    end

    it "stamps a verified claim anchor on the opening user message only (matched by turn id, not text)" do
      turn_id = "123e4567-e89b-12d3-a456-426614174009"
      allow(backend).to receive(:complete).and_return(
        Samagotchi::LLM::ModelResult.new(text: "hello back", exhausted: false, pending_tool_calls: false, tool_activity: [],
                                         conversation: [{ role: "user", content: "hi" },
                                                        { role: "user", content: "hi", turn_id: turn_id },
                                                        { role: "model", content: "hello back" }])
      )
      session = make_session
      seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174000")
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")

      ended = nil
      engine.run_turn(session, "hi", id: turn_id, verify: verify,
                                     on_event: ->(e) { ended = e if e[:type] == :turn_completed })
      earlier, opening = session.messages.select { |message| message[:role] == "user" }

      # The end event says so too (a live page's data-verify), as it names the turn.
      expect(ended).to include(turn_id: turn_id, verify: true)

      expect(earlier).not_to have_key(:verify)
      expect(opening[:verify]).to eq(verify.to_h)
      session.messages.reject { |message| message[:role] == "user" }.each do |message|
        expect(message).not_to have_key(:verify)
      end
    end

    describe "a Revise turn's stamp" do
      let(:v1) { "123e4567-e89b-12d3-a456-426614174010" }
      let(:v2) { "123e4567-e89b-12d3-a456-426614174011" }
      let(:v3) { "123e4567-e89b-12d3-a456-426614174012" }
      let(:history) { [{ role: "user", content: "write the ticket", turn_id: v1 }, { role: "model", content: "PROJ-1: a long draft" }] }

      def run_revise(engine, session, revises:, answer: "PROJ-1: shorter", events: [])
        conversation = session.messages + [{ role: "user", content: "shorter", turn_id: v3 }, { role: "model", content: answer }]
        allow(backend).to receive(:complete).and_return(
          Samagotchi::LLM::ModelResult.new(text: answer, conversation: conversation, exhausted: false,
                                           pending_tool_calls: false, tool_activity: [])
        )
        engine.run_turn(session, "shorter", id: v3, revises: Samagotchi::ReviseAnchor.new(turn_id: revises),
                                            on_event: proc { |event| events << event })
      end

      def opening(session, turn_id) = session.messages.find { |message| message[:turn_id] == turn_id }

      it "is stamped on the opening prompt of a completed turn with an answer, and carried by :turn_completed" do
        session = make_session
        session.messages = history.dup
        events = []

        run_revise(build_engine(profile: "gemma4"), session, revises: v1, events: events)

        expect(opening(session, v3)[:revises]).to eq(turn_id: v1)
        expect(opening(session, v1)).not_to have_key(:revises)
        expect(events.find { |event| event[:type] == :turn_completed }[:revises]).to eq(turn_id: v1)
      end

      it "is not stamped on a turn that ended with no answer" do
        session = make_session
        session.messages = history.dup
        events = []

        run_revise(build_engine(profile: "gemma4"), session, revises: v1, answer: "", events: events)

        expect(opening(session, v3)).not_to have_key(:revises)
        expect(events.find { |event| event[:type] == :turn_completed }).not_to have_key(:revises)
      end

      it "is not stamped on a failed turn" do
        session = make_session
        session.messages = history.dup
        allow(backend).to receive(:complete).and_raise(IOError, "boom")

        expect do
          build_engine(profile: "gemma4").run_turn(session, "shorter", id: v3,
                                                                       revises: Samagotchi::ReviseAnchor.new(turn_id: v1))
        end.to raise_error(IOError)

        expect(session.messages.select { |message| message.key?(:revises) }).to be_empty
      end

      it "re-targets a draft a stamped turn already revised to its stack's top" do
        session = make_session
        session.messages = history + [{ role: "user", content: "cut it", turn_id: v2, revises: { turn_id: v1 } },
                                      { role: "model", content: "PROJ-1: cut" }]
        events = []

        run_revise(build_engine(profile: "gemma4"), session, revises: v1, events: events)

        expect(opening(session, v3)[:revises]).to eq(turn_id: v2)
        expect(events.find { |event| event[:type] == :turn_completed }[:revises]).to eq(turn_id: v2)
      end

      def self_edit(message) = Samagotchi::LLMContextEdit.on(message)[Samagotchi::LLMContextEdit::SELF]

      it "drops the old answer from what is sent (by chi), its ✂ row at the turn's end before :turn_completed" do
        session = make_session
        session.messages = history.dup
        events = []

        run_revise(build_engine(profile: "gemma4"), session, revises: v1, events: events)

        old = session.messages.find { |message| message[:content] == "PROJ-1: a long draft" }
        expect(self_edit(old)).to have_attributes(kind: :drop, by: "chi", note: "revised in turn 2")
        expect(self_edit(opening(session, v1))).to be_nil
        sent = Samagotchi::LLMContextView.new.messages(session.messages).map { |message| message[:content] }
        expect(sent).to include("write the ticket", "(dropped by chi: revised in turn 2)", "PROJ-1: shorter")
        expect(sent).not_to include("PROJ-1: a long draft")
        types = events.map { |event| event[:type] }
        expect(types.index(:llm_context_edited)).to be < types.index(:turn_completed)
        expect(events.find { |event| event[:type] == :llm_context_edited }).to include(moment: "turn_end")
      end

      it "leaves the old answer sent after a Revise that stopped at its step limit (no finished new answer)" do
        session = make_session
        session.messages = history.dup
        step = { role: "model", content: "Let me check. <|tool_call>call:read{path:<|\"|>a<|\"|>}<tool_call|>" }
        conversation = session.messages + [{ role: "user", content: "shorter", turn_id: v3 }, step,
                                           { role: "tool_response", content: "[read] a", tool_ids: ["t1"] }]
        allow(backend).to receive(:complete).and_return(
          Samagotchi::LLM::ModelResult.new(text: "", conversation: conversation, exhausted: true, pending_tool_calls: true,
                                           tool_activity: [])
        )
        events = []

        build_engine(profile: "gemma4").run_turn(session, "shorter", id: v3, revises: Samagotchi::ReviseAnchor.new(turn_id: v1),
                                                                     on_event: proc { |event| events << event })

        expect(session.messages.none? { |message| message.key?(:edits) }).to be(true)
        expect(events.map { |event| event[:type] }).not_to include(:llm_context_edited)
        expect(events.find { |event| event[:type] == :turn_completed }).to be_truthy
      end

      it "leaves the old answer sent after a canceled Revise (no anchor)" do
        session = make_session
        session.messages = history.dup
        # Its answer came before the cancel: only the canceled outcome keeps the old one sent.
        conversation = session.messages + [{ role: "user", content: "shorter", turn_id: v3 },
                                           { role: "model", content: "PROJ-1: short" }]
        allow(backend).to receive(:complete).and_return(
          Samagotchi::LLM::ModelResult.new(text: "PROJ-1: short", conversation: conversation, exhausted: false,
                                           pending_tool_calls: false, tool_activity: [], canceled: true,
                                           cancellation_reason: "user_interrupt")
        )
        events = []

        build_engine(profile: "gemma4").run_turn(session, "shorter", id: v3, revises: Samagotchi::ReviseAnchor.new(turn_id: v1),
                                                                     on_event: proc { |event| events << event })

        expect(session.messages.none? { |message| message.key?(:edits) }).to be(true)
        expect(events.map { |event| event[:type] }).not_to include(:llm_context_edited)
      end

      it "is not stamped when no prompt carries the draft's turn (a stale page, a rolled-back turn)" do
        session = make_session
        session.messages = history.dup
        gone = "123e4567-e89b-12d3-a456-426614174099"
        expect(Samagotchi::Log).to receive(:warn).with(:turn, "revise_anchor_rejected", turn_id: gone, reason: :turn_missing)

        run_revise(build_engine(profile: "gemma4"), session, revises: gone)

        expect(opening(session, v3)).not_to have_key(:revises)
      end
    end

    it "records a verdict only for a completed verify turn" do
      session = make_session
      seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174000", answer: "## **the   [claim](https://example.test/claim)**")
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174001"
      answer = "Verdict: CONFIRMED — supported by the source"
      verified_result = Samagotchi::LLM::ModelResult.new(
        text: answer,
        conversation: [{ role: "user", content: "check", turn_id: check_turn_id },
                       { role: "model", content: answer }],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: []
      )
      allow(backend).to receive(:complete).and_return(verified_result)
      events = []

      engine.run_turn(session, "check", id: check_turn_id, origin: { author: "p:guest" }, verify: verify,
                                         on_event: proc { |event| events << event })

      expect(session.verdicts).to contain_exactly(
        hash_including(anchor: verify.to_h, verdict: "confirmed", reason: "supported by the source",
                       by: "p:guest", check_turn_id: check_turn_id, at: a_kind_of(String))
      )
      expect(events.find { |event| event[:type] == :turn_completed }[:verdict]).to eq(session.verdicts.first)
    end

    it "matches a quote selected across a table row's cells (the page copies them without the pipes)" do
      session = make_session
      seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174000",
                         answer: "| name | value |\n|---|---|\n| cap | $2 per grant |")
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "cap\t$2 per grant")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174001"
      answer = "Verdict: confirmed — the grant default"
      allow(backend).to receive(:complete).and_return(
        Samagotchi::LLM::ModelResult.new(text: answer,
                                         conversation: [{ role: "user", content: "check", turn_id: check_turn_id },
                                                        { role: "model", content: answer }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      )

      engine.run_turn(session, "check", id: check_turn_id, verify: verify)

      expect(session.verdicts.map { |record| record[:verdict] }).to eq(["confirmed"])
    end

    it "matches a quote as the pages show the answer: the session's folder relative, home as ~, a secret redacted" do
      session = make_session
      session.working_directory = File.join(Dir.home, "proj")
      engine = build_engine(profile: "gemma4")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174001"
      answer = "Verdict: confirmed — read it"
      allow(backend).to receive(:complete) do
        Samagotchi::LLM::ModelResult.new(text: answer,
                                         conversation: [{ role: "user", content: "check", turn_id: check_turn_id },
                                                        { role: "model", content: answer }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      end
      source = "The cache lives in `#{Dir.home}/proj/lib/cache.rb`, notes in #{Dir.home}/notes/a.md, " \
               "key sk-ant-abcdefghijklmnopqrstu."
      quotes = ["The cache lives in lib/cache.rb, notes in ~/notes/a.md",
                "notes in ~/notes/a.md, key [redacted].",
                "The cache lives in #{Dir.home}/proj/lib/cache.rb"]
      quotes.each do |quote|
        seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174000", answer: source)
        session.verdicts = []
        verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: quote)

        engine.run_turn(session, "check", id: check_turn_id, verify: verify)

        expect(session.verdicts.map { |record| record[:anchor] }).to eq([verify.to_h]), quote
      end
    end

    it "does not stamp or record a verdict when the anchor turn is unknown" do
      session = make_session
      seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174009")
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174001"
      answer = "Verdict: confirmed — supported by the source"
      allow(backend).to receive(:complete).and_return(
        Samagotchi::LLM::ModelResult.new(text: answer,
                                         conversation: [{ role: "user", content: "check", turn_id: check_turn_id },
                                                        { role: "model", content: answer }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      )
      expect(Samagotchi::Log).to receive(:warn).with(:turn, "verify_anchor_rejected",
                                                     turn_id: verify.turn_id, reason: :turn_missing)

      ended = nil
      engine.run_turn(session, "check", id: check_turn_id, verify: verify,
                                        on_event: ->(e) { ended = e if e[:type] == :turn_completed })

      expect(session.verdicts).to be_empty
      expect(session.messages.find { |message| message[:turn_id] == check_turn_id }).not_to have_key(:verify)
      expect(ended).not_to have_key(:verify)
    end

    it "does not stamp or record a verdict when the quote is absent with case-sensitive matching" do
      session = make_session
      seed_verify_source(session, "123e4567-e89b-12d3-a456-426614174000", answer: "**The claim**")
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174001"
      answer = "Verdict: confirmed — supported by the source"
      allow(backend).to receive(:complete).and_return(
        Samagotchi::LLM::ModelResult.new(text: answer,
                                         conversation: [{ role: "user", content: "check", turn_id: check_turn_id },
                                                        { role: "model", content: answer }],
                                         exhausted: false, pending_tool_calls: false, tool_activity: [])
      )

      engine.run_turn(session, "check", id: check_turn_id, verify: verify)

      expect(session.verdicts).to be_empty
      expect(session.messages.find { |message| message[:turn_id] == check_turn_id }).not_to have_key(:verify)
    end

    it "runs every turn of a participant's Verify fresh child as theirs, whoever started it" do
      parent = make_session
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")
      seed_verify_source(parent, verify.turn_id)
      parent.save
      session = make_session
      session.parent_id = parent.id
      session.verify_fresh = Samagotchi::VerifyFreshOrigin.new(author: "p:guest", mode: "review", of: "c1", anchor: verify)
      engine = build_engine(profile: "gemma4")
      check_turn_id = "123e4567-e89b-12d3-a456-426614174005"
      answer = "Verdict: refuted — no such key"
      model_result = Samagotchi::LLM::ModelResult.new(
        text: answer, conversation: [{ role: "user", content: "check", turn_id: check_turn_id }, { role: "model", content: answer }],
        exhausted: false, pending_tool_calls: false, tool_activity: []
      )
      authors = []
      allow(backend).to receive(:complete) do
        authors << engine.turn_author
        model_result
      end

      engine.run_turn(session, "check", id: check_turn_id, origin: { client_id: "web:owner" }, verify: verify)

      expect(authors).to eq(["p:guest"])
      expect(session.verdicts.last).to include(by: "p:guest", verdict: "refuted")
    end

    it "does not parse verdict text from a regular turn or a verify turn with a non-verdict final line" do
      session = make_session
      engine = build_engine(profile: "gemma4")
      verify = Samagotchi::VerifyAnchor.new(turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim")
      regular_result = Samagotchi::LLM::ModelResult.new(
        text: "Verdict: confirmed — looks right",
        conversation: [{ role: "user", content: "regular", turn_id: "123e4567-e89b-12d3-a456-426614174002" },
                       { role: "model", content: "Verdict: confirmed — looks right" }],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: []
      )
      allow(backend).to receive(:complete).and_return(regular_result)
      engine.run_turn(session, "regular", id: "123e4567-e89b-12d3-a456-426614174002")

      seed_verify_source(session, verify.turn_id)
      malformed_result = Samagotchi::LLM::ModelResult.new(
        text: "Verdict: confirmed — looks right\nNo final verdict",
        conversation: [{ role: "user", content: "verify", turn_id: "123e4567-e89b-12d3-a456-426614174003" },
                       { role: "model", content: "Verdict: confirmed — looks right\nNo final verdict" }],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: []
      )
      allow(backend).to receive(:complete).and_return(malformed_result)
      engine.run_turn(session, "verify", id: "123e4567-e89b-12d3-a456-426614174003", verify: verify)

      expect(session.verdicts).to be_empty
    end

    it "emits turn_started, forwards raw kernel events, then turn_completed" do
      events = []
      allow(backend).to receive(:complete) do |**kwargs|
        cb = kwargs[:on_stream_event]
        cb.call(type: :generation_started, iteration: 1)
        cb.call(type: :generation_completed, iteration: 1, content: "hello back")
        result
      end
      session = make_session
      engine = build_engine(profile: "gemma4")

      engine.run_turn(session, "hi", on_event: proc { |event| events << event })

      types = events.map { |e| e[:type] }
      expect(types.first).to eq(:turn_started)
      expect(types.last).to eq(:turn_completed)
      expect(types).to include(:generation_started, :generation_completed)

      # Raw kernel events are forwarded unchanged, but a generation's end
      # gets its speed and the session's token totals.
      # A generation's start names the model the turn ran on (model_ref).
      expect(events.find { |e| e[:type] == :generation_started })
        .to eq(type: :generation_started, iteration: 1, model_ref: "Gemma-4B-it")
      completed = events.find { |e| e[:type] == :generation_completed }
      expect(completed).to include(type: :generation_completed, iteration: 1, content: "hello back", speed: nil)
      expect(completed[:tokens]).to include(prompt_sum: 0, completion_sum: 0, last_decode_tps: nil)
      # One model: no per-model rows (SessionMetrics::ModelSegment.rows).
      expect(completed[:model_segments]).to eq([])

      # Higher-level Engine events carry turn boundaries + session id.
      expect(events.find { |e| e[:type] == :turn_started })
        .to include(session_id: session.id, prompt: "hi")
      expect(events.find { |e| e[:type] == :turn_completed }[:result]).to be_a(Samagotchi::LLM::ModelResult)
    end

    it "puts the generation's speed and the session's totals on :generation_completed, from the server's timings" do
      events = []
      allow(backend).to receive(:complete) do |**kwargs|
        cb = kwargs[:on_stream_event]
        cb.call(type: :generation_started, iteration: 1)
        cb.call(type: :generation_chunk, iteration: 1, content: "hi",
                payload: { "usage" => { "prompt_tokens" => 300, "completion_tokens" => 40,
                                        "prompt_tokens_details" => { "cached_tokens" => 280 } },
                           "timings" => { "predicted_per_second" => 87.46, "predicted_ms" => 457.0 } })
        cb.call(type: :generation_completed, iteration: 1)
        result
      end
      engine = build_engine(profile: "gemma4")

      engine.run_turn(make_session, "hi", on_event: proc { |event| events << event })

      completed = events.find { |e| e[:type] == :generation_completed }
      expect(completed[:speed]).to eq(decode_tps: 87.5, source: "server")
      expect(completed[:tokens]).to include(prompt_sum: 300, completion_sum: 40, cached_sum: 280, last_decode_tps: 87.5)
      # The metrics counted the generation once.
      expect(engine.metrics.snapshot[:tokens]).to include(prompt_sum: 300, completion_sum: 40)
    end

    it "emits turn_canceled (not turn_completed) when the result is canceled" do
      canceled_result = Samagotchi::LLM::ModelResult.new(
        text: "",
        conversation: [],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: [],
        canceled: true,
        cancellation_reason: "user_interrupt"
      )
      events = []
      allow(backend).to receive(:complete).and_return(canceled_result)
      session = make_session
      engine = build_engine(profile: "gemma4")

      engine.run_turn(session, "hi", on_event: proc { |event| events << event })

      types = events.map { |e| e[:type] }
      expect(types).to include(:turn_canceled)
      expect(types).not_to include(:turn_completed)
      expect(events.find { |e| e[:type] == :turn_canceled }[:cancellation_reason]).to eq("user_interrupt")
    end

    it "does not raise when the event sink raises" do
      allow(backend).to receive(:complete).and_return(result)
      session = make_session
      engine = build_engine(profile: "gemma4")

      expect do
        engine.run_turn(session, "hi", on_event: proc { |_event| raise "boom" })
      end.not_to raise_error
    end

    it "logs a sink's error instead of dropping it" do
      allow(backend).to receive(:complete).and_return(result)
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      build_engine(profile: "gemma4").run_turn(make_session, "hi", on_event: proc { |_event| raise "boom" })
      expect(Samagotchi::Log).to have_received(:warn).with(:turn, "sink_failed", hash_including(error: "RuntimeError", msg: "boom")).at_least(:once)
    end

    it "forwards tool_call_completed output and output_truncated to the event sink" do
      engine = build_engine(profile: "gemma4")
      events = []
      allow(backend).to receive(:complete) do |**kwargs|
        kwargs[:on_stream_event]&.call(
          type: :tool_call_completed,
          output: "[read]\nhi",
          output_truncated: false,
          activity: { action: "reading file", tool: "read", params: 'path="x"', status: "ok" }
        )
        result
      end

      engine.run_turn(make_session, "hi", on_event: proc { |event| events << event })

      completed = events.find { |event| event[:type] == :tool_call_completed }
      expect(completed[:output]).to eq("[read]\nhi")
      expect(completed[:output_truncated]).to be(false)
    end

    describe "generation_chunk lanes" do
      # The loop that streamed a chunk split it (KernelLoop's per-generation
      # ThoughtStreamSplitter, the chat loop's reasoning field): the Engine
      # passes its lanes on as they are and splits nothing itself.
      def stream_turn_chunks(engine, session, chunks)
        events = []
        allow(backend).to receive(:complete) do |**kwargs|
          cb = kwargs[:on_stream_event]
          cb.call(type: :generation_started, iteration: 1)
          chunks.each { |c| cb.call(c.merge(type: :generation_chunk, iteration: 1)) }
          result
        end
        engine.run_turn(session, "hi", on_event: proc { |e| events << e })
        events.select { |e| e[:type] == :generation_chunk }
      end

      it "passes a split chunk on unchanged" do
        chunk = { content: "<think>a</think>b", text: "b", thinking: "a" }
        got = stream_turn_chunks(build_engine(profile: "qwen36"), make_session, [chunk]).first
        expect(got).to eq(chunk.merge(type: :generation_chunk, iteration: 1))
      end

      it "doesn't split a chunk that came without lanes" do
        chunk = { content: "<think>a</think>b" }
        got = stream_turn_chunks(build_engine(profile: "qwen36"), make_session, [chunk]).first
        expect(got).to eq(chunk.merge(type: :generation_chunk, iteration: 1))
      end
    end
  end

  # The model is fixed in #generate, after the before_turn hooks: a hook's
  # switch is the model the turn's generations name (not the one at
  # :turn_started).
  describe ":generation_started's model_ref" do
    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

    let(:result) do
      Samagotchi::LLM::ModelResult.new(text: "ok", conversation: [{ role: "user", content: "hi" }, { role: "model", content: "ok" }],
                                       exhausted: false, pending_tool_calls: false, tool_activity: [])
    end

    it "names the model a before_turn hook switched to" do
      events = []
      allow(backend).to receive(:complete) do |**kwargs|
        kwargs[:on_stream_event].call(type: :generation_started, iteration: 1)
        result
      end
      engine = build_engine(profile: "gemma4")
      engine.register_hook(:before_turn) { engine.switch_model!("Qwen3-14B") }

      engine.run_turn(make_session, "hi", on_event: proc { |event| events << event })

      expect(events.find { |e| e[:type] == :generation_started }[:model_ref]).to eq("Qwen3-14B")
      expect(engine.metrics.snapshot[:turn_records].last[:model_ref]).to eq("Qwen3-14B")
    end
  end

  describe "#switch_model!" do
    it "drops the client's cached context window (the new model may run with another -c)" do
      allow(client).to receive(:invalidate_context_window!)

      build_engine.switch_model!("Qwen3-14B")

      expect(client).to have_received(:invalidate_context_window!)
    end
  end

  describe "context window per turn" do
    before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

    it "drops the cached window once the turn is over (the server may have restarted with another -c)" do
      calls = []
      allow(client).to receive(:invalidate_context_window!) { calls << :invalidate }
      allow(backend).to receive(:complete) do
        calls << :run
        Samagotchi::LLM::ModelResult.new(text: "ok", conversation: [], exhausted: false, pending_tool_calls: false, tool_activity: [])
      end

      build_engine(profile: "gemma4").run_turn(make_session, "hi")

      expect(calls).to eq(%i[run invalidate])
    end

    # The turn's own profile probe and window probe read one answer: the
    # clear must not come between them.
    it "does not drop the window the turn's probe read before it generates" do
      calls = []
      allow(client).to receive(:invalidate_context_window!) { calls << :invalidate }
      allow(Samagotchi::ContextWindow).to receive(:resolve) { calls << :window_probe; nil }
      allow(backend).to receive(:complete) do
        calls << :run
        Samagotchi::LLM::ModelResult.new(text: "ok", conversation: [], exhausted: false, pending_tool_calls: false, tool_activity: [])
      end

      build_engine(profile: "gemma4").run_turn(make_session, "hi")

      expect(calls).to eq(%i[run invalidate])
    end
  end

  describe "idle recap construction", :recap do
    around do |example|
      saved = ENV.values_at("SAMAGOTCHI_RECAP_BASE_URL", "SAMAGOTCHI_RECAP_MODEL")
      ENV["SAMAGOTCHI_RECAP_BASE_URL"] = "http://localhost:8080/v1"
      ENV["SAMAGOTCHI_RECAP_MODEL"] = "gemma-small"
      example.run
    ensure
      ENV["SAMAGOTCHI_RECAP_BASE_URL"], ENV["SAMAGOTCHI_RECAP_MODEL"] = saved
    end

    it "builds the recap job from configured settings" do
      expect(build_engine.recap).to be_a(Samagotchi::IdleRecap)
    end

    it "an explicit recap: false kwarg wins over configured settings" do
      expect(build_engine(recap: false).recap).to be_nil
    end
  end

  describe "#subscribe / persistent observer" do
    let(:result) do
      Samagotchi::LLM::ModelResult.new(
        text: "hello back",
        conversation: [{ role: "user", content: "hi" }, { role: "model", content: "hello back" }],
        exhausted: false,
        pending_tool_calls: false,
        tool_activity: []
      )
    end

    # Stub the kernel so it emits a small set of raw events on each run.
    def stub_backend_events
      allow(backend).to receive(:complete) do |**kwargs|
        cb = kwargs[:on_stream_event]
        cb.call(type: :generation_started, iteration: 1)
        cb.call(type: :generation_completed, iteration: 1, content: "hello back")
        result
      end
    end

    # Stub the kernel, run a turn with a no-op on_event sink, and return nothing.
    def run_turn_with_raw_events(engine, session, prompt)
      stub_backend_events
      engine.run_turn(session, prompt, on_event: ->(_event) {})
    end

    it "delivers every event across multiple turns to a single observer" do
      events = []
      engine = build_engine(profile: "gemma4")
      engine.subscribe(observer: ->(event) { events << event })
      session = make_session

      2.times { |i| run_turn_with_raw_events(engine, session, "hi #{i}") }

      expect(events.map { |e| e[:type] }.count(:turn_started)).to eq(2)
      expect(events.map { |e| e[:type] }.count(:turn_completed)).to eq(2)
      expect(events.map { |e| e[:type] }).to include(:generation_started, :generation_completed)
      # event_seq is strictly increasing and consecutive across turns.
      seqs = events.map { |e| e[:event_seq] }
      expect(seqs.first).to eq(1)
      expect(seqs).to eq((1..seqs.length).to_a)
    end

    it "delivers identical events to multiple subscribers" do
      first = []
      second = []
      engine = build_engine(profile: "gemma4")
      engine.subscribe(observer: ->(event) { first << event })
      engine.subscribe(observer: ->(event) { second << event })
      session = make_session
      run_turn_with_raw_events(engine, session, "hi")
      expect(first).to eq(second)
      expect(first).not_to be_empty
    end

    it "carries a recap's created_at on :recap_ready, for the UIs' recap time" do
      events = []
      engine = build_engine(profile: "gemma4")
      engine.subscribe(observer: ->(event) { events << event })

      engine.emit_recap(recap: "did things", generation: 3, covered: 4, created_at: "2026-10-24T12:32:00Z")

      expect(events.last).to include(type: :recap_ready, recap: "did things", generation: 3, covered: 4,
                                     created_at: "2026-10-24T12:32:00Z")
    end

    it "exposes a monotonic engine-local event_count that increments per emitted event" do
      engine = build_engine(profile: "gemma4")
      expect(engine.event_count).to eq(0)
      session = make_session
      run_turn_with_raw_events(engine, session, "hi")
      expect(engine.event_count).to eq(4) # turn_started + 2 raw kernel + turn_completed
    end

    it "stops delivery after unsubscribe but leaves other subscribers intact" do
      dropped = []
      kept = []
      engine = build_engine(profile: "gemma4")
      handle = engine.subscribe(observer: ->(event) { dropped << event })
      engine.subscribe(observer: ->(event) { kept << event })
      session = make_session

      run_turn_with_raw_events(engine, session, "hi 1")
      handle.unsubscribe
      run_turn_with_raw_events(engine, session, "hi 2")

      expect(dropped.map { |e| e[:type] }).to eq(%i[turn_started generation_started generation_completed turn_completed])
      expect(kept.map { |e| e[:type] }).to eq(%i[turn_started generation_started generation_completed turn_completed] * 2)
    end

    it "isolates a raising observer so the turn completes and others still receive" do
      other = []
      engine = build_engine(profile: "gemma4")
      engine.subscribe(observer: ->(_event) { raise "boom" })
      engine.subscribe(observer: ->(event) { other << event })
      session = make_session

      expect { run_turn_with_raw_events(engine, session, "hi") }.not_to raise_error
      expect(other.map { |e| e[:type] }).to include(:turn_started, :turn_completed)
    end

    it "leaves on_event: un-sequenced while the observer receives a sequenced copy" do
      on_events = []
      observer_events = []
      engine = build_engine(profile: "gemma4")
      engine.subscribe(observer: ->(event) { observer_events << event })
      stub_backend_events
      session = make_session
      engine.run_turn(session, "hi", on_event: ->(event) { on_events << event })

      expect(on_events.count).to eq(observer_events.count)
      expect(on_events.first).not_to have_key(:event_seq)
      expect(observer_events.first).to have_key(:event_seq)
      expect(on_events.map { |e| e[:type] }).to eq(observer_events.map { |e| e[:type] })
    end

    it "does not deliver past events to a subscriber added after a turn ran" do
      engine = build_engine(profile: "gemma4")
      session = make_session
      run_turn_with_raw_events(engine, session, "hi")

      events = []
      engine.subscribe(observer: ->(event) { events << event })
      run_turn_with_raw_events(engine, session, "hi again")

      expect(events.map { |e| e[:type] }).to eq(%i[turn_started generation_started generation_completed turn_completed])
    end

    it "unsubscribe(nil) on the engine does not raise" do
      engine = build_engine(profile: "gemma4")
      expect { engine.unsubscribe(handle: nil) }.not_to raise_error
    end

    describe "#session_state_snapshot" do
      it "includes a metrics snapshot key carrying per-session analytics" do
        engine = build_engine(profile: "gemma4")
        snap = engine.session_state_snapshot
        expect(snap).to have_key(:metrics)
        expect(snap[:metrics]).to be_a(Hash)
        expect(snap[:metrics][:turns]).to eq(0)
      end

      it "carries the session's own title (nil without one or before a session exists)" do
        engine = build_engine(profile: "gemma4")
        expect(engine.session_state_snapshot).to include(title: nil)

        engine.session = make_session
        engine.session.first_preview = "hey chi"
        expect(engine.session_state_snapshot).to include(title: nil)

        engine.session.title = "Coordinator"
        expect(engine.session_state_snapshot).to include(title: "Coordinator")
      end

      it "carries the session's parent_id (nil before a session exists)" do
        engine = build_engine(profile: "gemma4")
        expect(engine.session_state_snapshot).to include(parent_id: nil)
      end
    end
  end

  describe "construction with a session model and no config default" do
    around do |example|
      original = ENV.fetch("SAMAGOTCHI_DEFAULT_MODEL", nil)
      original_xdg = ENV["XDG_CONFIG_HOME"]
      Dir.mktmpdir("samagotchi-empty") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
        example.run
      ensure
        if original.nil?
          ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        else
          ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
        end
        ENV["XDG_CONFIG_HOME"] = original_xdg
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
      end
    end

    it "builds without kernel: under a no-default config, and its kernel uses the session model" do
      engine = described_class.new(client: test_client, model_name: "splash:some-id")

      kernel = engine.instance_variable_get(:@kernel)
      expect(kernel).to be_a(Samagotchi::KernelLoop)
      expect(kernel.tool_host.turn_settings.model_name).to eq("splash:some-id")
    end
  end
end
