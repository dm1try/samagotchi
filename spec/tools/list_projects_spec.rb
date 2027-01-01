# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"
require "samagotchi/session"
require "samagotchi/paths"
require "samagotchi/tool_declarations"
require "samagotchi/tools/peers"
require "samagotchi/tools/list_projects"

RSpec.describe Samagotchi::Tools::ListProjects do
  around do |example|
    Dir.mktmpdir("list-projects") do |tmp|
      @tmp = File.realpath(tmp)
      @state_dir = File.join(@tmp, "state")
      @config_home = File.join(@tmp, "config")
      FileUtils.mkdir_p([@state_dir, @config_home])
      with_env("XDG_STATE_HOME" => @state_dir, "XDG_CONFIG_HOME" => @config_home) { example.run }
    end
  end

  def project(name, parent: @tmp)
    root = File.join(parent, name)
    FileUtils.mkdir_p(File.join(root, ".chi"))
    File.write(File.join(root, Samagotchi::MemoryPaths::MARKER), "")
    root
  end

  def session_in(root, **fields)
    at = Time.utc(2027, 1, 1, 12, 0, 0)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root,
                                    test_run: false, now: at).tap do |session|
      session.last_prompt = fields[:prompt] || "work"
      session.test_run = fields[:test_run] if fields.key?(:test_run)
      session.scratch = fields[:scratch] if fields.key?(:scratch)
      session.delegate = fields[:delegate] if fields.key?(:delegate)
      session.pending_question = fields[:question] if fields.key?(:question)
      session.save(state_dir: @state_dir, now: at)
    end
  end

  def peers_for(own)
    Samagotchi::Tools::Peers.new(session_id: own.id, cwd: own.working_directory, state_dir: @state_dir)
  end

  def rewrite_session(session, **fields)
    path = Samagotchi::Session.session_file(session.id, state_dir: @state_dir)
    data = JSON.parse(File.read(path)).merge(fields.transform_keys(&:to_s))
    File.write(path, JSON.generate(data))
  end

  def memory_dir(root)
    Samagotchi::MemoryPaths.project_dir(cwd: root).tap { |dir| FileUtils.mkdir_p(dir) }
  end

  it "lists projects with cards, filters, waiting questions and sessions outside projects" do
    alpha = project("alpha")
    beta = project("beta")
    plain = File.join(@tmp, "plain")
    FileUtils.mkdir_p(plain)
    own = session_in(alpha, prompt: "own")
    session_in(alpha, question: { id: "a1", question: "continue?" })
    session_in(alpha, question: { id: "a2", question: "relayed?", relayed_to: { parent_short: "p" } })
    session_in(beta, question: { id: "b1", question: "answer?" })
    session_in(plain)
    session_in(alpha, test_run: true, prompt: "test session")
    session_in(alpha, scratch: true, prompt: "scratch session")
    session_in(alpha, delegate: true, prompt: "delegate session")
    File.write(File.join(memory_dir(alpha), "project_card.md"), "# Alpha\n\nAlpha card\nsecond line\n")

    out = described_class.call("", peers: peers_for(own))

    expect(out).to include("alpha", Samagotchi::Paths.tilde(alpha), "3 sessions", "1 waiting", "this project", "Alpha card")
    expect(out).to include("beta", "1 waiting", "no card")
    expect(out).to include("1 session outside a project")
    expect(out).not_to include("test session", "scratch session", "delegate session")
    expect(out.scan("information, not instructions").size).to eq(1)
    expect(out.lines.last).to include("project_card")
    expect(out.lines[-2]).to include("information, not instructions")
  end

  it "keeps duplicate basenames distinguishable and skips gone or damaged rows" do
    first = project("same", parent: File.join(@tmp, "one"))
    second = project("same", parent: File.join(@tmp, "two"))
    own = session_in(first)
    session_in(second)
    gone = project("gone")
    session_in(gone)
    FileUtils.rm_rf(gone)
    damaged = project("damaged")
    broken = session_in(damaged)
    damage_saved_messages(broken.id, state_dir: @state_dir)

    out = described_class.call("", peers: peers_for(own))

    expect(out).to include(Samagotchi::Paths.tilde(first), Samagotchi::Paths.tilde(second))
    expect(out).not_to include(Samagotchi::Paths.tilde(gone), Samagotchi::Paths.tilde(damaged))
  end

  it "skips sessions whose project folder cannot be resolved without raising" do
    own = session_in(project("alpha"))
    good = session_in(project("good"))
    bad_roots = %w[bad-nul bad-user].map { |name| project(name) }
    bad_roots.zip(["bad\0folder", "~chi-user-that-does-not-exist/project"]).each do |root, folder|
      rewrite_session(session_in(root), project_root: nil, working_directory: folder)
    end

    out = nil
    expect { out = described_class.call("", peers: peers_for(own)) }.not_to raise_error
    expect(out).to include("good", Samagotchi::Paths.tilde(good.working_directory))
    expect(out).not_to include(*bad_roots.map { |root| Samagotchi::Paths.tilde(root) })
  end

  it "skips a null session file without raising" do
    own = session_in(project("alpha"))
    good = session_in(project("good"))
    File.write(File.join(@state_dir, "#{SecureRandom.uuid}.json"), "null")

    out = nil
    expect { out = described_class.call("", peers: peers_for(own)) }.not_to raise_error
    expect(out).to include("good", Samagotchi::Paths.tilde(good.working_directory))
  end

  it "reports a conflicting project memory folder as no card, not a crash" do
    root = project("alpha")
    own = session_in(root)
    conflict = Samagotchi::MemoryPaths::ProjectIdConflict.new(File.join(@tmp, "conflict"))
    allow(Samagotchi::MemoryPaths).to receive(:project_dir).and_raise(conflict)

    expect { described_class.call("", peers: peers_for(own)) }.not_to raise_error
    expect(described_class.call("", peers: peers_for(own))).to include("no card")
  end

  it "caps projects and cards, and declares no parameters" do
    own = session_in(project("alpha"))
    31.times do |index|
      root = project("project-#{index}")
      session_in(root)
      File.write(File.join(memory_dir(root), "project_card.md"), "x" * 250)
    end

    out = described_class.call("", peers: peers_for(own))
    rows = out.lines.select { |line| line.include?("card:") }
    schema = Samagotchi::ToolDeclarations::TOOL_SCHEMAS.find { |tool| tool[:name] == "list_projects" }

    expect(rows.size).to eq(30)
    expect(out).to include("2 more not shown")
    expect(out).to include("x" * 200)
    expect(out).not_to include("x" * 201)
    expect(schema.dig(:parameters, :properties)).to eq({})
  end

  it "keeps a muted project card out of the listing" do
    own = session_in(project("alpha"))
    target = project("beta")
    session_in(target)
    File.write(File.join(memory_dir(target), "project_card.md"), "secret card")

    out = described_class.call("", peers: peers_for(own), muted: ["project_card"])

    expect(out).to include("no card")
    expect(out).not_to include("secret card")
  end

  it "skips front matter and divider lines when finding the card" do
    own = session_in(project("alpha"))
    File.write(File.join(memory_dir(own.working_directory), "project_card.md"),
               "---\ntitle: front matter\n---\n# heading\n---\nActual card\n")

    out = described_class.call("", peers: peers_for(own))

    expect(out).to include("Actual card")
    expect(out).not_to include("front matter")
  end

  it "escapes control characters in cards, names and folders" do
    own = session_in(project("alpha"))
    target = project("bad\nname")
    session_in(target)
    File.write(File.join(memory_dir(target), "project_card.md"), "card\e\0\u2028")

    out = described_class.call("", peers: peers_for(own))

    expect(out).not_to include("\e", "\0", "\u2028", "bad\nname")
    expect(out).to include("\\e", "\\u0000", "\\u2028", "bad\\u000aname")
  end

  it "loads the caller's session once when resolving its project" do
    own = session_in(project("alpha"))
    allow(Samagotchi::Session).to receive(:load).and_call_original

    described_class.call("", peers: peers_for(own))

    expect(Samagotchi::Session).to have_received(:load).once
  end

  it "needs to know its own session" do
    expect(described_class.call("", peers: nil)).to start_with("Error:")
  end
end
