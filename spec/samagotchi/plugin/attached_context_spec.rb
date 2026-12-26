# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "delegate"
require "samagotchi/plugin/context"

# ctx.context (docs/plugins.md, Attached context): a plugin attaches
# context to its session, through a bundle's provider (a URL) or with its
# own command, and lists what's attached.
RSpec.describe Samagotchi::Plugin::AttachedContext do
  let(:tmpdir) { Dir.mktmpdir("plugin-context") }
  let(:state_dir) { File.join(tmpdir, "state", "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir).tap do |s|
      s.save(state_dir: state_dir)
    end
  end
  let(:session_id) { session.id }
  let(:host) do
    Samagotchi::Plugin::Host.new(session_id: -> { session_id }, cwd: -> { tmpdir }, state_dir: -> { state_dir })
  end
  let(:ctx) { Samagotchi::Plugin::Context.new(bundle: "prs", label: "plugin.rb (bundle prs)", settings: {}, host: host) }
  let(:own) { Samagotchi::ContextSources.session_location(session.id, state_dir: state_dir) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }
  after { FileUtils.rm_rf(tmpdir) }

  def install_provider
    dir = File.join(Samagotchi::MemoryPaths.system_dir, ".bundles", "prs")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "manifest.json"), JSON.generate(
      "name" => "prs", "version" => "1.0.0", "files" => {},
      "context_providers" => [{ "match" => '\Ahttps://example\.com/pull/(\d+)', "name" => 'pr-\1',
                                "cmd" => "ruby {bundle_dir}/scripts/pr.rb {url}", "why" => "a PR" }]
    ))
  end

  it "attaches a URL through a provider to the session, by the plugin, with its own name and why" do
    install_provider

    name = ctx.context.attach(url: "https://example.com/pull/4", name: "pr-4", why: "branch x has open PR #4")

    expect(name).to eq("pr-4")
    expect(own.source("pr-4")).to have_attributes(
      provider: "prs", added_by: "plugin:prs", why: "branch x has open PR #4", hint: "https://example.com/pull/4",
      cmd: "ruby {bundle_dir}/scripts/pr.rb https://example.com/pull/4", scope: "session"
    )
  end

  it "attaches its own command, and leaves a source already attached as it is" do
    expect(ctx.context.attach(name: "date", cmd: "date", why: "the time", every_seconds: 60)).to eq("date")
    expect(own.source("date")).to have_attributes(cmd: "date", every_seconds: 60, added_by: "plugin:prs", provider: nil)

    expect(ctx.context.attach(name: "date", cmd: "other")).to eq("date")
    expect(own.source("date").cmd).to eq("date")
  end

  it "passes movable: through (nil: none, the default)" do
    ctx.context.attach(name: "date", cmd: "date", movable: false)
    ctx.context.attach(name: "ci", cmd: "ci")

    expect(own.source("date")).to have_attributes(movable: false, movable?: false)
    expect(own.source("ci")).to have_attributes(movable: nil, movable?: true)
  end

  it "doesn't attach again what was removed from the session (by its name or its URL), until an explicit add" do
    install_provider
    ctx.context.attach(url: "https://example.com/pull/4", name: "pr-4")
    own.remove("pr-4")

    expect(ctx.context.attach(url: "https://example.com/pull/4", name: "pr-4")).to be_nil
    expect(ctx.context.attach(url: "https://example.com/pull/4", name: "other")).to be_nil
    expect(ctx.context.declined?("pr-4")).to be(true)
    expect(own.sources).to eq([])

    # The user's own add (chi context add, the web's + URL) clears it.
    own.add(Samagotchi::ContextSources::Source.new(name: "pr-4", cmd: "x", every_seconds: nil, why: nil, hint: nil,
                                                   scope: "session", added_by: "cli", created_at: nil))
    expect(ctx.context.declined?("pr-4")).to be(false)
  end

  it "declines by URL (the provider's name and hint) and by name; an attach then returns nil" do
    install_provider

    expect(ctx.context.decline(url: "https://example.com/pull/4")).to eq("pr-4")
    expect(File.read(own.declined_path("pr-4"))).to eq("https://example.com/pull/4\n")
    expect(ctx.context.attach(url: "https://example.com/pull/4", name: "other")).to be_nil
    expect(ctx.context.declined?(url: "https://example.com/pull/4")).to be(true)
    expect(ctx.context.declined?("other", url: "https://example.com/pull/5")).to be(false)

    expect(ctx.context.decline(name: "ci")).to eq("ci")
    expect(ctx.context.declined?("ci")).to be(true)
    expect(ctx.context.attach(name: "ci", cmd: "date")).to be_nil
    expect(own.sources).to eq([])
  end

  it "keeps an attached source when it declines it" do
    ctx.context.attach(name: "ci", cmd: "date")
    ctx.context.decline(name: "ci")
    expect(own.source("ci")).not_to be_nil
  end

  it "attaches with force: true past a decline, clearing the markers by name and by URL" do
    install_provider
    ctx.context.decline(url: "https://example.com/pull/4", name: "old-name")
    ctx.context.decline(name: "pr-4")

    expect(ctx.context.attach(url: "https://example.com/pull/4", name: "pr-4", force: true)).to eq("pr-4")
    expect(own.source("pr-4")).not_to be_nil
    expect(ctx.context.declined?("pr-4")).to be(false)
    expect(ctx.context.declined?("old-name", url: "https://example.com/pull/4")).to be(false)
  end

  it "checks the URL even when the name isn't a source name" do
    install_provider
    ctx.context.decline(url: "https://example.com/pull/4")

    expect(ctx.context.declined?("Bad Name", url: "https://example.com/pull/4")).to be(true)
    expect(ctx.context.declined?("Bad Name")).to be(false)
  end

  it "returns the name when a second attach of the same source loses the race (a double click)" do
    install_provider
    racing = Class.new(SimpleDelegator) do
      def add(source)
        __getobj__.add(source) # the other attach, between the check and this add
        __getobj__.add(source)
      end
    end
    allow(Samagotchi::ContextSources).to receive(:session_location).and_return(racing.new(own))

    expect(ctx.context.attach(url: "https://example.com/pull/4", force: true)).to eq("pr-4")
    expect(own.source("pr-4")).not_to be_nil
  end

  it "proposes a candidate, once by name, and reads it back" do
    install_provider
    expect(ctx.context.candidates).to eq([])

    candidate = ctx.context.propose(url: "https://example.com/pull/4", title: "#4  Fix\nthe thing",
                                    describe: "more", mentions: ["#4", "feat/x", "#4", " "])

    expect(candidate).to have_attributes(name: "pr-4", url: "https://example.com/pull/4", cmd: nil, title: "#4 Fix the thing",
                                         describe: "more", mentions: ["#4", "feat/x"], proposed_by: "plugin:prs")
    expect(Time.iso8601(candidate.at)).to be_within(5).of(Time.now)
    expect(ctx.context.candidates).to eq([candidate])
    # Idempotent: the first proposal stays.
    expect(ctx.context.propose(url: "https://example.com/pull/4", title: "other")).to eq(candidate)
    expect(ctx.context.propose(name: "ci", cmd: "bin/ci", title: "CI")).to have_attributes(name: "ci", cmd: "bin/ci", url: nil)
    expect(ctx.context.candidates.map(&:name)).to eq(%w[ci pr-4])
    # Neither an attach nor a decline clears it.
    ctx.context.decline(name: "pr-4")
    expect(ctx.context.candidates.first(2).last).to eq(candidate)
  end

  it "proposes nothing the user removed (by name or URL), and says what it can't propose" do
    install_provider
    own.decline("pr-5", "https://example.com/pull/5")
    own.decline("other", "https://example.com/pull/6")

    expect(ctx.context.propose(url: "https://example.com/pull/5", title: "#5")).to be_nil
    expect(ctx.context.propose(url: "https://example.com/pull/6", title: "#6")).to be_nil
    expect(ctx.context.candidates).to eq([])
    expect { ctx.context.propose(url: "https://nowhere.example/1", title: "x") }.to raise_error(described_class::Error, /no installed bundle/)
    expect { ctx.context.propose(name: "x", title: "x") }.to raise_error(described_class::Error, /give url: or cmd:/)
    expect { ctx.context.propose(name: "x", cmd: "date", title: " ") }.to raise_error(described_class::Error, "give title:")
  end

  it "proposes nothing for a source attached already (by name or URL, any scope); an older chi's review session as any" do
    install_provider
    ctx.context.attach(url: "https://example.com/pull/7")
    expect(ctx.context.propose(url: "https://example.com/pull/7", title: "#7")).to be_nil
    expect(ctx.context.propose(url: "https://example.com/pull/7", name: "other", title: "#7")).to be_nil
    expect(ctx.context.candidates).to eq([])

    session.review = { "subjects" => ["a.md"] }
    session.save(state_dir: state_dir)
    expect(ctx.context.propose(url: "https://example.com/pull/8", title: "#8")).not_to be_nil
  end

  context "with the owner's prompts in the session already (a late proposal)" do
    let(:messages) { [{ role: "user", turn_id: "t1", content: "please review PR #4" }] }
    let(:host) do
      Samagotchi::Plugin::Host.new(session_id: -> { session_id }, cwd: -> { tmpdir }, state_dir: -> { state_dir },
                                   messages: -> { messages })
    end

    it "attaches a new candidate one of them mentions, its why naming the mention" do
      install_provider
      ctx.context.propose(url: "https://example.com/pull/4", title: "#4 Fix", mentions: ["#4"])

      expect(own.source("pr-4")).to have_attributes(why: "you mentioned #4", title: "#4 Fix", provider: "prs",
                                                    hint: "https://example.com/pull/4", added_by: "plugin:prs")
    end

    it "attaches nothing they don't mention" do
      install_provider
      ctx.context.propose(url: "https://example.com/pull/5", title: "#5 Other", mentions: ["#5"])

      expect(own.sources).to eq([])
    end

    it "hands a candidate none of them mentions to the judge, and a mentioned one not, logging each" do
      install_provider
      proposed = []
      host.candidate_proposed = ->(candidate) { proposed << candidate.name }
      ctx.context.propose(url: "https://example.com/pull/5", title: "#5 Other", mentions: ["#5"])
      ctx.context.propose(url: "https://example.com/pull/4", title: "#4 Fix", mentions: ["#4"])

      expect(proposed).to eq(["pr-5"])
      lines = log_lines.map { |line| line.values_at("kind", "name") }
      expect(lines).to eq([%w[proposed pr-5], %w[proposed pr-4], %w[mentioned pr-4]])
      expect(log_lines.last).to include("mention" => "#4", "session_id" => session_id)
    end
  end

  def log_lines
    path = Samagotchi::ContextCandidatesLog.path(state_dir)
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  it "logs a proposal once (with its title and plugin) and a withdrawal" do
    ctx.context.propose(name: "ci", cmd: "date", title: "CI")
    ctx.context.propose(name: "ci", cmd: "date", title: "CI again")
    ctx.context.withdraw("ci")
    ctx.context.withdraw("ci")

    expect(log_lines.map { |line| line["kind"] }).to eq(%w[proposed withdrawn])
    expect(log_lines.first).to include("title" => "CI", "by" => "plugin:prs", "name" => "ci")
    expect(File.stat(Samagotchi::ContextCandidatesLog.path(state_dir)).mode & 0o777).to eq(0o600)
  end

  it "withdraws a candidate, never detaching its source" do
    ctx.context.propose(name: "ci", cmd: "date", title: "CI")
    ctx.context.attach(name: "ci", cmd: "date")

    expect(ctx.context.withdraw("ci")).to be(true)
    expect(ctx.context.withdraw("ci")).to be(false)
    expect(ctx.context.withdraw("Bad Name")).to be(false)
    expect(ctx.context.candidates).to eq([])
    expect(own.source("ci")).not_to be_nil
  end

  it "lists the session's sources" do
    ctx.context.attach(name: "date", cmd: "date", why: "the time")
    expect(ctx.context.list).to eq([{ name: "date", scope: "session", why: "the time", hint: nil, fetched_at: nil,
                                      error: nil, provider: nil, summary: nil }])
  end

  it "lists a source's last summary and the hint its text gave" do
    ctx.context.attach(name: "date", cmd: "date", why: "the time", hint: "first hint")
    own.record_text("date", Samagotchi::ContextSources::Fetched.new(text: "noon", summary: "it is noon", wake: false,
                                                                    hint: "pushed hint"))

    expect(ctx.context.list.first).to include(hint: "pushed hint", summary: "it is noon")
    expect(ctx.context.list.first[:fetched_at]).not_to be_nil
  end

  describe "#snapshots" do
    def source(name) = Samagotchi::ContextSources::Source.new(name: name, cmd: "x", every_seconds: nil, why: nil, hint: "h-#{name}",
                                                              scope: nil, added_by: "spec", created_at: nil)

    def with_text(location, name, text)
      location.add(source(name).with(scope: location.scope))
      location.record_text(name, Samagotchi::ContextSources::Fetched.new(text: text, summary: nil, wake: false, hint: nil)) if text
    end

    # test_run: false: under CI=true a new session is a test_run one, which #snapshots leaves out.
    def saved_in(cwd, test_run: false, **)
      Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: cwd, test_run: test_run, **)
                         .tap { |s| s.save(state_dir: state_dir) }
    end

    let(:repo) { File.join(tmpdir, "repo").tap { |dir| FileUtils.mkdir_p(dir) && system("git", "init", "-q", dir, exception: true) } }

    it "reads the latest texts of this project's sources and its sessions' own, never running a command" do
      in_repo = saved_in(repo)
      key = Samagotchi::Plugin::Project.for(repo).key
      project = Samagotchi::ContextSources.project_location(key, state_dir: state_dir)
      with_text(project, "board", "the board")
      with_text(Samagotchi::ContextSources.session_location(in_repo.id, state_dir: state_dir), "pr-1", "PR one")
      with_text(Samagotchi::ContextSources.session_location(in_repo.id, state_dir: state_dir), "empty", nil)
      loose = saved_in(tmpdir) # its folder is in no project
      with_text(Samagotchi::ContextSources.session_location(loose.id, state_dir: state_dir), "elsewhere", "not this project's")
      test_run = saved_in(repo, test_run: true)
      with_text(Samagotchi::ContextSources.session_location(test_run.id, state_dir: state_dir), "t", "a test's")
      expect(Open3).not_to receive(:capture3)
      host.cwd = -> { repo }

      rows = Samagotchi::Plugin::Context.new(bundle: "k", label: "k", settings: {}, host: host).context.snapshots
      expect(rows.map { |row| row.except(:fetched_at, :revision) }).to eq(
        [{ name: "board", scope: "project", session_id: nil, hint: "h-board", text: "the board" },
         { name: "pr-1", scope: "session", session_id: in_repo.id, hint: "h-pr-1", text: "PR one" }]
      )
      expect(rows).to all(be_frozen)
      expect(rows.first[:revision]).to eq(Samagotchi::ContextSources.revision_of("the board"))
    end

    it "reads a moved marked project's old sessions and their context by id" do
      old = File.join(tmpdir, "old-notes")
      new = File.join(tmpdir, "new-notes")
      project_id = "notes-1a2b3c4d"
      FileUtils.mkdir_p(File.join(old, ".chi"))
      File.write(File.join(old, ".chi", "project.yml"), "id: #{project_id}\n")
      old_session = saved_in(old)
      with_text(Samagotchi::ContextSources.session_location(old_session.id, state_dir: state_dir), "old-pr", "old text")
      FileUtils.mv(old, new)
      new_session = saved_in(new)
      with_text(Samagotchi::ContextSources.session_location(new_session.id, state_dir: state_dir), "new-pr", "new text")
      other = saved_in(repo)
      with_text(Samagotchi::ContextSources.session_location(other.id, state_dir: state_dir), "other-pr", "other text")
      host.cwd = -> { new }

      rows = Samagotchi::Plugin::Context.new(bundle: "k", label: "k", settings: {}, host: host).context.snapshots
      expect(rows.map { |row| row[:name] }).to include("old-pr", "new-pr")
      expect(rows.map { |row| row[:name] }).not_to include("other-pr")
      expect(rows.find { |row| row[:name] == "old-pr" }[:text]).to eq("old text")
    end

    it "does not read the original's context for a copy with a claimed id" do
      original = File.join(tmpdir, "original-notes")
      copy = File.join(tmpdir, "copied-notes")
      project_id = "copy-context-1a2b3c4d"
      [original, copy].each do |dir|
        FileUtils.mkdir_p(File.join(dir, ".chi"))
        File.write(File.join(dir, ".chi", "project.yml"), "id: #{project_id}\n")
      end
      original_session = saved_in(original)
      with_text(Samagotchi::ContextSources.session_location(original_session.id, state_dir: state_dir), "original-pr", "original text")
      copy_session = saved_in(copy)
      with_text(Samagotchi::ContextSources.session_location(copy_session.id, state_dir: state_dir), "copy-pr", "copy text")
      memories = Samagotchi::MemoryPaths.scope_dir("project", cwd: original)
      FileUtils.mkdir_p(memories)
      File.write(File.join(memories, ".root"), "#{File.realpath(original)}\n")
      host.cwd = -> { copy }

      project = Samagotchi::Plugin::Project.for(copy)
      rows = Samagotchi::Plugin::Context.new(bundle: "k", label: "k", settings: {}, host: host).context.snapshots
      expect(project.key).to be_nil
      expect(rows.map { |row| row[:name] }).to include("copy-pr")
      expect(rows.map { |row| row[:name] }).not_to include("original-pr")

      # Nor the copy's for the original, which holds the claim.
      host.cwd = -> { original }
      rows = Samagotchi::Plugin::Context.new(bundle: "k", label: "k", settings: {}, host: host).context.snapshots
      expect(rows.map { |row| row[:name] }).to eq(["original-pr"])
    end

    it "reads the sessions in no project's for a folder in none" do
      loose = saved_in(tmpdir)
      with_text(Samagotchi::ContextSources.session_location(loose.id, state_dir: state_dir), "notes", "loose notes")
      saved_in(repo).then { |s| with_text(Samagotchi::ContextSources.session_location(s.id, state_dir: state_dir), "pr", "x") }

      expect(ctx.context.snapshots.map { |row| [row[:name], row[:session_id]] }).to eq([["notes", loose.id]])
    end
  end

  it "says why it can't attach" do
    expect { ctx.context.attach(url: "https://nowhere.example/1") }
      .to raise_error(described_class::Error, "no installed bundle resolves https://nowhere.example/1")
    expect { ctx.context.attach(name: "x") }.to raise_error(described_class::Error, /give url: or cmd:/)
    expect { ctx.context.attach(name: "Bad Name", cmd: "date") }.to raise_error(described_class::Error, /isn't a source name/)
    expect { ctx.context.attach(name: "x", cmd: "date", every_seconds: 5) }.to raise_error(described_class::Error, /least is 30/)
  end

  context "with a session id whose file isn't saved yet (a plugin command before the first turn)" do
    let(:session_id) { "aaaabbbb-1111-2222-3333-444455556666" }

    it "lists nothing" do
      expect(ctx.context.list).to eq([])
    end
  end

  context "with no session yet" do
    let(:session_id) { nil }

    it "attaches, declines and offers nothing" do
      expect { ctx.context.attach(name: "date", cmd: "date") }.to raise_error(described_class::Error, "this session has no id yet")
      expect { ctx.context.decline(name: "date") }.to raise_error(described_class::Error, "this session has no id yet")
      expect { ctx.context.propose(name: "date", cmd: "date", title: "date") }.to raise_error(described_class::Error, "this session has no id yet")
      expect(ctx.context.list).to eq([])
      expect(ctx.context.declined?("date", url: "https://x")).to be(false)
      expect(ctx.context.candidates).to eq([])
    end
  end
end

# ctx.scratch? and ctx.delegate?: what a plugin's auto-attach skips (D12).
RSpec.describe Samagotchi::Plugin::Context, "session kind" do
  let(:tmpdir) { Dir.mktmpdir("plugin-kind") }
  let(:state_dir) { File.join(tmpdir, "sessions").tap { |d| FileUtils.mkdir_p(d) } }

  after { FileUtils.rm_rf(tmpdir) }

  def ctx_for(session, scratch: false)
    host = Samagotchi::Plugin::Host.new(session_id: -> { session&.id }, cwd: -> { tmpdir }, state_dir: -> { state_dir },
                                        scratch: -> { scratch })
    described_class.new(bundle: "b", label: "l", settings: {}, host: host)
  end

  def make(**opts)
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir, **opts)
                       .tap { |s| s.save(state_dir: state_dir) }
  end

  it "says which session a continue's link continues (nil for any other)" do
    previous = make
    link = make(continues: previous.id)
    expect([ctx_for(link).continues, ctx_for(previous).continues, ctx_for(nil).continues]).to eq([previous.id, nil, nil])
  end

  it "reads what the continue left behind, read-only (none for another session)" do
    previous = make
    loc = Samagotchi::ContextSources.session_location(previous.id, state_dir: state_dir)
    loc.add(Samagotchi::ContextSources::Source.new(name: "claude-inbox", cmd: nil, every_seconds: nil, why: nil,
                                                   hint: "/tmp/a.sock", scope: "session", added_by: "cli",
                                                   created_at: "2026-10-31T10:00:00Z"))
    link = make(continues: previous.id)
    Samagotchi::ContextSources.move(from: previous.id, to: link.id, mode: :continue, state_dir: state_dir)

    expect(ctx_for(link).context.left_behind)
      .to eq([Samagotchi::ContextSources::Left.new(name: "claude-inbox", hint: "/tmp/a.sock", from: previous.id)])
    expect(ctx_for(previous).context.left_behind).to eq([])
    expect(ctx_for(nil).context.left_behind).to eq([])
    expect(ctx_for(link).context).not_to respond_to(:write_left)
  end

  it "says whether the session is a scratch one or a delegate child" do
    parent = make
    expect(ctx_for(parent)).to have_attributes(scratch?: false, delegate?: false)
    expect(ctx_for(parent, scratch: true).scratch?).to be(true)
    expect(ctx_for(make(parent_id: parent.id, delegate: true)).delegate?).to be(true)
    expect(ctx_for(nil).delegate?).to be(false)
  end
end
