# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

RSpec.describe "Plugin audiences reload" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-audiences-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    stub_const("Samagotchi::Plugin::ReloadCheck::OUT_OF_SCOPE", Samagotchi::Plugin::ReloadCheck::OUT_OF_SCOPE - [:audiences])
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after do
    @engine&.shutdown
    FileUtils.rm_rf(tmpdir)
  end

  def source(body = audience)
    "class Plugin\n def register(chi)\n #{body}\n end\nend\n"
  end

  def audience(contract = 1)
    %(chi.audience "participant", contract: #{contract}, interest: ["generation_chunk"], outputs: ["generation_chunk"], ) +
      %(projector: ->(_viewer) { Object.new }, fold: -> { Object.new })
  end

  def write_bundle(name, code)
    dir = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), code)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(code)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def install(name, code)
    dir = write_bundle(name, code)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def edit(dir, code) = File.write(File.join(dir, "plugin.rb"), code)
  def build_engine = @engine = Samagotchi::Engine.new(client: client)
  def reload(name) = @engine.reload_plugin(name, ask: ->(_) {})
  def declaration = @engine.audience_declarations.fetch("participant")

  it "reloads participants with the new declaration live" do
    dir = File.join(tmpdir, "participants")
    FileUtils.cp_r(File.expand_path("../../../lib/samagotchi/bundles/participants", __dir__), dir)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: "participants", scope: "system", strict: false, force: true, dev: true).run
    build_engine
    old = declaration
    path = File.join(dir, "plugin.rb")
    File.write(path, "#{File.read(path)}\n# changed\n")
    expect(reload("participants").kind).to eq(:reloaded)
    expect(declaration).not_to equal(old)
    expect(declaration.projector).not_to equal(old.projector)
  end

  it "keeps the old declaration when a build uses another contract" do
    dir = install("thing", source)
    build_engine
    initial = declaration
    edit(dir, "#{source}\n# accepted\n")
    expect(reload("thing").kind).to eq(:reloaded)
    old = declaration
    expect(old).not_to equal(initial)
    edit(dir, source(audience(99)))
    expect(reload("thing").kind).to eq(:failed)
    expect(declaration).to equal(old)
  end

  it "removes a dropped audience from declared names" do
    dir = install("thing", source)
    build_engine
    edit(dir, source(""))
    expect(reload("thing").kind).to eq(:reloaded)
    expect(@engine.audience_declarations.names).not_to include("participant")
  end

  it "calls the worker seam once after a switch" do
    dir = install("thing", source)
    build_engine
    calls = []
    @engine.audiences_changed = ->(bundle) { calls << bundle; 0 }
    edit(dir, "#{source}\n# new\n")
    expect(reload("thing").kind).to eq(:reloaded)
    expect(calls).to eq(["thing"])
  end

  it "never calls the worker seam for a failed or refused reload" do
    dir = install("thing", source)
    build_engine
    calls = []
    @engine.audiences_changed = ->(bundle) { calls << bundle; 0 }
    edit(dir, source(audience(99)))
    expect(reload("thing").kind).to eq(:failed)
    expect(reload("missing").kind).to eq(:unknown)
    expect(calls).to be_empty
  end

  it "restores the old declaration when a later swap step raises" do
    dir = install("thing", source)
    build_engine
    initial = declaration
    edit(dir, "#{source}\n# accepted\n")
    expect(reload("thing").kind).to eq(:reloaded)
    old = declaration
    expect(old).not_to equal(initial)
    edit(dir, "#{source}\n# new\n")
    allow(@engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hook broke")
    expect(reload("thing")).to have_attributes(kind: :failed, detail: include("hook broke"))
    expect(declaration).to equal(old)
  end

  it "--out removes and --back restores a test bundle's audience" do
    build_engine
    dir = write_bundle("thing", source)
    command = Samagotchi::ReloadCommand.new(engine: @engine)
    run = ->(line) { command.run(line, confirm: true, user_ui: true)[1] }
    expect(run.call("thing --from #{dir}")).to eq(:ok)
    expect(run.call("thing --out")).to eq(:ok)
    expect(declaration).to be_nil
    expect(run.call("thing --back")).to eq(:ok)
    expect(declaration).not_to be_nil
  end

  it "refuses another bundle declaring the occupied name in a reload" do
    owner = install("owner", source)
    dir = install("other", source(""))
    build_engine
    initial = declaration
    edit(owner, "#{source}\n# accepted\n")
    expect(reload("owner").kind).to eq(:reloaded)
    old = declaration
    expect(old).not_to equal(initial)
    edit(dir, source)
    expect(reload("other").kind).to eq(:failed)
    expect(declaration).to equal(old)
  end

  it "reports a worker seam raise as trouble while the switch stands" do
    dir = install("thing", source)
    build_engine
    old = declaration
    @engine.audiences_changed = ->(_) { raise "swap broke" }
    edit(dir, "#{source}\n# new\n")
    outcome = reload("thing")
    expect(outcome).to have_attributes(kind: :reloaded, trouble: include("swap broke"))
    expect(declaration).not_to equal(old)
  end

  it "reports one person, two people, and nobody following; the agent note gets the same words" do
    dir = install("thing", source)
    build_engine
    allow(@engine).to receive(:plugin_note)
    command = Samagotchi::ReloadCommand.new(engine: @engine)
    [1, 2, 0].each do |count|
      @engine.audiences_changed = ->(_) { count }
      edit(dir, "#{source}\n# #{count}\n")
      text, status = command.run("thing", confirm: true, user_ui: true)
      expect(status).to eq(:ok)
      sentence = case count
                 when 1 then "1 person following this session sees their page draw again."
                 when 2 then "2 people following this session see their page draw again."
                 end
      if sentence
        expect(text).to include(sentence)
        expect(@engine).to have_received(:plugin_note).with(include(sentence))
      else
        expect(text).not_to include("following this session")
      end
    end
  end

  it "warns when the participant view is dropped" do
    dir = install("thing", source)
    build_engine
    edit(dir, source(""))
    text, status = Samagotchi::ReloadCommand.new(engine: @engine).run("thing", confirm: true, user_ui: true)
    expect(status).to eq(:ok)
    expect(text).to include("It has no participant view now: invited people can't follow this session or send turns until a version with one runs.")
  end
end
