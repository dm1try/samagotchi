# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

RSpec.describe "Plugin reload with toolkits" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-toolkits-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }
  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow_any_instance_of(Samagotchi::Engine).to receive_messages(history?: true, cache_restart_tokens: 41_000)
  end

  after { FileUtils.rm_rf(tmpdir) }

  def source(prompt: "OLD", add: [], remove: [], description: nil)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.toolkit("coding", base: "lean", add: #{add.inspect}, remove: #{remove.inspect}, prompt: #{prompt.inspect}, description: #{description.inspect})
        end
      end
    RUBY
  end

  def install(name, text)
    dir = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), text)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(text)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def engine
    Samagotchi::Engine.new(client: client).tap do |value|
      value.session = session
      session.messages << { role: "model", content: "answer" }
    end
  end

  def reload(value, line)
    output, status, _changed, confirm = Samagotchi::ReloadCommand.new(engine: value).run(line, confirm: true, user_ui: true)
    { output: output, status: status, confirm: confirm }
  end

  def hash(text) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(text)}\n")

  it "asks when the session's kit prompt changes, then applies it on the next turn" do
    old = source
    dir = install("probe", old)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")

    new_text = source(prompt: "NEW LONGER")
    File.write(File.join(dir, "plugin.rb"), new_text)
    asked = reload(value, "probe")

    expect(asked[:status]).to eq(:ok)
    expect(asked[:output]).to include("changes toolkit coding, which this session is on", "prompt text")
    expect(asked[:confirm].line).to eq("/reload probe --to #{hash(new_text)[0, 8]} --yes")

    applied = reload(value, "probe --to #{hash(new_text)[0, 8]} --yes")
    expect(applied[:output]).to include("This session's toolkit changed")
    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.toolkit_explained.resolved.prompt).to eq("NEW LONGER")
  end

  it "does not ask for a description-only change or for a session on another kit" do
    old = source
    dir = install("probe", old)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    new_text = source(prompt: "OLD", description: "changed")
    File.write(File.join(dir, "plugin.rb"), new_text)

    expect(reload(value, "probe")[:confirm]).to be_nil
    expect(reload(value, "probe")[:output]).to include("already running")
  end

  it "refuses a kit whose base no longer resolves and keeps the old registry" do
    old = source
    dir = install("probe", old)
    value = engine
    File.write(File.join(dir, "plugin.rb"), source.gsub('base: "lean"', 'base: "missing"'))

    answer = reload(value, "probe")
    expect(answer[:status]).to eq(:error)
    expect(answer[:output]).to include("toolkit coding", "no toolkit named missing")
    expect(value.toolkit_kits.key?("coding")).to be(true)
  end
end
