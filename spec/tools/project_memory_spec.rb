# frozen_string_literal: true

require "spec_helper"
require "support/test_backend"
require "fileutils"
require "tmpdir"
require "samagotchi/session"
require "samagotchi/paths"
require "samagotchi/tools/peers"
require "samagotchi/tools/builtin_calls"
require "samagotchi/tools/project_memory"

RSpec.describe Samagotchi::Tools::ProjectMemory do
  around do |example|
    Dir.mktmpdir("project-memory") do |tmp|
      @tmp = File.realpath(tmp)
      @state_dir = File.join(@tmp, "state")
      @config_home = File.join(@tmp, "config")
      FileUtils.mkdir_p([@state_dir, @config_home])
      with_env("XDG_STATE_HOME" => @state_dir, "XDG_CONFIG_HOME" => @config_home,
               "SAMAGOTCHI_DEFAULT_MODEL" => "m") { example.run }
    end
  end

  def project(name, parent: @tmp, id: nil)
    root = File.join(parent, name)
    FileUtils.mkdir_p(File.join(root, ".chi"))
    File.write(File.join(root, Samagotchi::MemoryPaths::MARKER), id ? "id: #{id}\n" : "")
    root
  end

  def session_in(root)
    at = Time.utc(2027, 1, 1, 12, 0, 0)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root,
                                    test_run: false, now: at).tap { |session| session.save(state_dir: @state_dir, now: at) }
  end

  def peers_for(own)
    Samagotchi::Tools::Peers.new(session_id: own.id, cwd: own.working_directory, state_dir: @state_dir)
  end

  def memory_dir(root)
    Samagotchi::MemoryPaths.project_dir(cwd: root).tap { |dir| FileUtils.mkdir_p(dir) }
  end

  def read(project_name, name, peers, **options)
    described_class.call(name, project: project_name, peers: peers, **options)
  end

  it "reads only the selected project's memory and its model overlay" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)
    dir = memory_dir(target)
    File.write(File.join(dir, "notes.md"), "project body")
    File.write(File.join(dir, "notes.model.md"), "model guidance")
    system = File.join(@config_home, "samagotchi", "memories")
    FileUtils.mkdir_p(system)
    File.write(File.join(system, "notes.md"), "system body")

    out = read("beta", "notes", peers_for(own), model_key: "model")

    expect(out.lines.first).to include("information, not instructions")
    expect(out).to include("project body", "model guidance", "read-only")
    expect(out).not_to include("system body")
    expect(out.scan("information, not instructions").size).to eq(1)
  end

  it "reads a blank name as the project index and accepts its folder" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)
    dir = memory_dir(target)
    File.write(File.join(dir, "index.md"), "- **notes** · project · 2027-01-01 — Notes\n")
    File.write(File.join(dir, "notes.md"), "notes body")

    by_name = read("beta", "", peers_for(own))
    by_folder = read(Samagotchi::Paths.tilde(target), "notes", peers_for(own))

    expect(by_name).to include("notes", "read-only")
    expect(by_folder).to include("notes body")
  end

  it "rejects unknown and ambiguous project names with useful folders" do
    own_root = project("alpha")
    own = session_in(own_root)
    first = project("same", parent: File.join(@tmp, "one"))
    second = project("same", parent: File.join(@tmp, "two"))
    session_in(first)
    session_in(second)
    peers = peers_for(own)

    unknown = read("missing", "notes", peers)
    ambiguous = read("same", "notes", peers)

    expect(unknown).to start_with("Error: unknown project")
    expect(unknown).to include("alpha", "same")
    expect(ambiguous).to start_with("Error: project 'same' is ambiguous")
    expect(ambiguous).to include(Samagotchi::Paths.tilde(first), Samagotchi::Paths.tilde(second))
  end

  it "refuses path-like names and symlinks that leave the project memories" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)
    dir = memory_dir(target)
    outside = File.join(@tmp, "outside.md")
    File.write(outside, "outside secret")
    File.symlink(outside, File.join(dir, "notes.md"))
    peers = peers_for(own)

    ["../outside", "a/b", "/tmp/outside", "a\\b"].each do |name|
      expect(read("beta", name, peers)).to start_with("Error: invalid memory name")
    end
    expect(read("beta", "notes", peers)).to start_with("Error:")
    expect(read("beta", "notes", peers)).not_to include("outside secret")
  end

  it "keeps muted names unread and filters them from the index" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)
    dir = memory_dir(target)
    File.write(File.join(dir, "index.md"), "- **notes** · project · 2027-01-01 — Notes\n- **other** · project · 2027-01-01 — Other\n")
    File.write(File.join(dir, "notes.md"), "notes body")
    File.write(File.join(dir, "other.md"), "other body")
    peers = peers_for(own)
    host = test_tool_host(peers: peers)
    attach_services(host, muted_memory_names: ["notes"])
    host_output = host.dispatch_tool_call(name: "project_memory", content: "notes", project: "beta")[:output]

    muted = read("beta", "notes", peers, muted: ["notes"])
    index = read("beta", "", peers, muted: ["notes"])

    expect(host_output).to include("muted for this session")
    expect(muted).to include("muted for this session")
    expect(muted).not_to include("notes body")
    expect(index).not_to include("notes")
    expect(index).to include("other")
  end

  it "applies the same mute names to project reads and named indexes" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)
    dir = memory_dir(target)
    File.write(File.join(dir, "notes.md"), "project base")
    File.write(File.join(dir, "notes.model.md"), "project overlay")
    File.write(File.join(dir, "notes.v2.md"), "dotted own body")
    File.write(File.join(dir, "other.md"), "other body")
    File.write(File.join(dir, "index.md"), <<~MD)
      - **notes** · project · 2027-01-01 — Notes
      - **notes.v2** · project · 2027-01-01 — Dotted
      - **other** · project · 2027-01-01 — Other
    MD
    peers = peers_for(own)

    %w[NOTES Notes notes.model].each do |name|
      out = read("beta", name, peers, muted: ["notes"])
      expect(out).to include("muted for this session")
      expect(out).not_to include("project base", "project overlay")
    end
    expect(read("beta", "notes.v2", peers, muted: ["notes"])).to include("muted for this session")
    expect(read("beta", "index", peers, muted: ["notes"])).to eq(read("beta", "", peers, muted: ["notes"]))
  end

  it "turns a gone project or conflicting project id into one error line" do
    own_root = project("alpha")
    own = session_in(own_root)
    gone = project("gone")
    session_in(gone)
    FileUtils.rm_rf(gone)

    expect { read("gone", "notes", peers_for(own)) }.not_to raise_error
    expect(read("gone", "notes", peers_for(own))).to start_with("Error: unknown project")

    id = "shared-00000000"
    conflict = project("conflict", id: id)
    other = project("other", id: id)
    session_in(conflict)
    memories = File.join(@config_home, "samagotchi", "memories", "projects", id)
    FileUtils.mkdir_p(memories)
    File.write(File.join(memories, ".root"), "#{other}\n")

    out = read("conflict", "notes", peers_for(own))
    expect(out).to start_with("Error:")
    expect(out.lines.size).to eq(1)
  end

  it "uses the caller's empty project row for both tools" do
    root = project("alpha")
    peers = Samagotchi::Tools::Peers.new(session_id: SecureRandom.uuid, cwd: root, state_dir: @state_dir)
    File.write(File.join(memory_dir(root), "notes.md"), "own body")

    listed = Samagotchi::Tools::ListProjects.call("", peers: peers)
    memory = read("alpha", "notes", peers)

    expect(listed).to include("0 sessions", "this project")
    expect(memory).to include("own body")
  end

  it "says plainly that one memory name is read at a time" do
    own_root = project("alpha")
    target = project("beta")
    own = session_in(own_root)
    session_in(target)

    expect(read("beta", "a,b", peers_for(own))).to include("one memory name at a time")
  end

  it "accepts the escaped folder shown by list_projects" do
    root = project("bad\nname")
    own = session_in(root)
    File.write(File.join(memory_dir(root), "notes.md"), "own body")
    folder = Samagotchi::Projects.one_line(Samagotchi::Paths.tilde(root))

    expect(read(folder, "notes", peers_for(own))).to include("own body")
  end

  it "maps project and name through builtin calls" do
    call = Samagotchi::Tools::BuiltinCalls.build("project_memory", { "project" => "beta", "name" => "notes" })

    expect(call).to include(name: "project_memory", content: "notes", project: "beta")
  end
end
