# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "json"
require "tmpdir"
require "samagotchi/archive_store"
require "samagotchi/engine"
require "samagotchi/plugin/context"
require "samagotchi/session"
require "samagotchi/testing/host"
require "samagotchi/testing/recorder"

# ctx.projects: every project's saved-session rows, read through the real
# Engine host and the bundle test kit's host.
RSpec.describe Samagotchi::Plugin::Context, "#projects" do
  let(:row_keys) { %i[name root sessions waiting updated_at card memories_dir].freeze }

  around do |example|
    Dir.mktmpdir("ctx-projects") do |tmp|
      @tmp = File.realpath(tmp)
      @state_dir = File.join(@tmp, "state")
      @config_home = File.join(@tmp, "config")
      FileUtils.mkdir_p([@state_dir, @config_home])
      with_env("XDG_STATE_HOME" => @state_dir, "XDG_CONFIG_HOME" => @config_home) { example.run }
    end
  end

  def project(name, parent: @tmp, id: nil)
    root = File.join(parent, name)
    FileUtils.mkdir_p(File.join(root, ".chi"))
    File.write(File.join(root, Samagotchi::MemoryPaths::MARKER), id ? "id: #{id}\n" : "")
    root
  end

  def session_in(root, now: Time.utc(2027, 1, 1, 12, 0, 0), **fields)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root,
                                    test_run: false, now: now).tap do |session|
      session.test_run = fields[:test_run] if fields.key?(:test_run)
      session.scratch = fields[:scratch] if fields.key?(:scratch)
      session.delegate = fields[:delegate] if fields.key?(:delegate)
      session.pending_question = fields[:question] if fields.key?(:question)
      session.save(state_dir: @state_dir, now: now)
    end
  end

  def rewrite_session(session, **fields)
    path = Samagotchi::Session.session_file(session.id, state_dir: @state_dir)
    data = JSON.parse(File.read(path)).merge(fields.transform_keys(&:to_s))
    File.write(path, JSON.generate(data))
  end

  def memory_dir(root)
    Samagotchi::MemoryPaths.project_dir(cwd: root).tap { |dir| FileUtils.mkdir_p(dir) }
  end

  def context_with(host)
    described_class.new(bundle: "hub", label: "plugin.rb (bundle hub)", settings: {}, host: host)
  end

  def engine_context(session = nil, muted: [])
    engine = Samagotchi::Engine.new(client: double("client"), plugins: false, model_name: "m", muted_memories: muted)
    engine.session_state_dir = @state_dir
    engine.session = session if session
    context_with(engine.send(:plugin_host))
  end

  def kit_context(recorder)
    context_with(Samagotchi::Testing::Host.build(recorder))
  end

  it "returns every project newest first, without the tool's 30-row cap, as frozen rows" do
    own = session_in(project("own"), now: Time.utc(2027, 1, 1, 11, 0, 0))
    roots = Array.new(31) do |index|
      root = project("project-#{index}")
      session_in(root, now: Time.utc(2027, 1, 1, 12, 0, index))
      root
    end
    File.write(File.join(memory_dir(roots.first), "project_card.md"), "x" * 250)

    rows = engine_context(own).projects

    expect(rows.size).to eq(32)
    expect(rows.first[:root]).to eq(roots.last)
    expect(rows).to be_frozen
    expect(rows).to all(satisfy(&:frozen?))
    expect(rows).to all(satisfy { |row| row.keys.sort == row_keys.sort })
    carded = rows.find { |row| row[:root] == roots.first }
    expect(carded[:card]).to eq("x" * 200)
    expect(carded[:memories_dir]).to eq(Samagotchi::MemoryPaths.project_dir(cwd: roots.first))
  end

  it "is empty before a session exists and includes an own project with no saved session" do
    expect(engine_context(nil).projects).to eq([])
    expect(engine_context(nil).projects).to be_frozen

    root = project("unsaved")
    own = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root,
                                          test_run: false, now: Time.utc(2027, 1, 1, 12, 0, 0))
    rows = engine_context(own).projects

    expect(rows.map { |row| row[:root] }).to eq([root])
    expect(rows.first[:sessions]).to eq(0)
  end

  it "gives a nil card for project_card mutes in any letter case" do
    own = session_in(project("own"))
    target = project("target")
    session_in(target)
    File.write(File.join(memory_dir(target), "project_card.md"), "secret card")

    %w[project_card PROJECT_CARD PrOjEcT_CaRd].each do |mute|
      row = engine_context(own, muted: [mute]).projects.find { |project| project[:root] == target }
      expect(row[:card]).to be_nil, mute
    end
  end

  it "skips a damaged session without raising" do
    own = session_in(project("own"))
    damaged_root = project("damaged")
    damaged = session_in(damaged_root)
    damage_saved_messages(damaged.id, state_dir: @state_dir)

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    expect(rows.map { |row| row[:root] }).not_to include(damaged_root)
  end

  it "skips sessions whose project folder cannot be resolved without raising" do
    own = session_in(project("own"))
    good = session_in(project("good"))
    bad_roots = %w[bad-nul bad-user].map { |name| project(name) }
    bad_roots.zip(["bad\0folder", "~chi-user-that-does-not-exist/project"]).each do |root, folder|
      rewrite_session(session_in(root), project_root: nil, working_directory: folder)
    end

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    expect(rows.map { |row| row[:root] }).to include(own.working_directory, good.working_directory)
    expect(rows.map { |row| row[:root] }).not_to include(*bad_roots)
  end

  it "skips a null session file without raising" do
    own = session_in(project("own"))
    good = session_in(project("good"))
    File.write(File.join(@state_dir, "#{SecureRandom.uuid}.json"), "null")

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    expect(rows.map { |row| row[:root] }).to include(own.working_directory, good.working_directory)
  end

  it "does not turn an unreadable state dir into no projects" do
    own = session_in(project("own"))
    allow(Samagotchi::Session).to receive(:list).and_raise(Errno::EACCES)

    expect { engine_context(own).projects }.to raise_error(Errno::EACCES)
  end

  it "skips a project folder that is gone without raising" do
    own = session_in(project("own"))
    gone = project("gone")
    session_in(gone)
    FileUtils.rm_rf(gone)

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    expect(rows.map { |row| row[:root] }).not_to include(gone)
  end

  it "returns nil memories_dir and card for a conflicting project id without raising" do
    own = session_in(project("own"))
    id = "shared-00000000"
    conflict = project("conflict", id: id)
    other = project("other", id: id)
    session_in(conflict)
    memories = File.join(@config_home, "samagotchi", "memories", "projects", id)
    FileUtils.mkdir_p(memories)
    File.write(File.join(memories, ".root"), "#{other}\n")

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    row = rows.find { |project| project[:root] == conflict }
    expect(row[:memories_dir]).to be_nil
    expect(row[:card]).to be_nil
  end

  it "does not read a card symlink that leaves the project memories" do
    own = session_in(project("own"))
    target = project("target")
    session_in(target)
    outside = File.join(@tmp, "outside.md")
    File.write(outside, "outside secret")
    File.symlink(outside, File.join(memory_dir(target), "project_card.md"))

    rows = nil
    expect { rows = engine_context(own).projects }.not_to raise_error
    row = rows.find { |project| project[:root] == target }
    expect(row[:card]).to be_nil
    expect(rows.to_s).not_to include("outside secret")
  end

  it "does not count delegate, archived, scratch or test_run sessions" do
    root = project("own")
    own = session_in(root, question: { id: "q1", question: "continue?" })
    session_in(root, question: { id: "q2", question: "relayed?", relayed_to: { parent_short: "p" } })
    session_in(root, delegate: true)
    session_in(root, scratch: true)
    session_in(root, test_run: true)
    archived = session_in(root)
    Samagotchi::ArchiveStore.archive(archived.id, state_dir: @state_dir)

    row = engine_context(own).projects.find { |project| project[:root] == root }
    expect(row[:sessions]).to eq(2)
    expect(row[:waiting]).to eq(1)
  end

  it "has the same row keys in the Engine and test kit contexts" do
    own = session_in(project("own"))
    engine_rows = engine_context(own).projects
    recorder = Samagotchi::Testing::Recorder.new
    kit = kit_context(recorder)
    expect(kit.projects).to eq([])

    recorder.set(projects: engine_rows)
    kit_rows = kit.projects
    expect(kit_rows.map { |row| row.keys.sort }).to eq(engine_rows.map { |row| row.keys.sort })
    expect(kit_rows).to be_frozen
    expect(kit_rows).to all(satisfy(&:frozen?))
  end
end
