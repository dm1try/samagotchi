# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/reload_command"
require "samagotchi/toolkit_command"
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
    allow_any_instance_of(Samagotchi::Engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)
  end

  after { FileUtils.rm_rf(tmpdir) }

  def source(prompt: "OLD", add: [], remove: [], description: nil, kit_name: "coding")
    <<~RUBY
      class Plugin
        def register(chi)
          chi.toolkit(#{kit_name.inspect}, base: "lean", add: #{add.inspect}, remove: #{remove.inspect}, prompt: #{prompt.inspect}, description: #{description.inspect})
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

  def folder(name, text)
    dir = File.join(tmpdir, "folder-#{name}")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), text)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(text)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def engine(with_reply: true)
    Samagotchi::Engine.new(client: client).tap do |value|
      value.session = session
      allow(value).to receive(:history?).and_return(with_reply)
      session.messages << { role: "model", content: "answer" } if with_reply
    end
  end

  def reload(value, line)
    output, status, _changed, confirm = Samagotchi::ReloadCommand.new(engine: value).run(line, confirm: true, user_ui: true)
    { output: output, status: status, confirm: confirm }
  end

  def hash(text) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(text)}\n")

  it "reloads a copy of the shipped coordinator bundle with an edited coding prompt" do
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

  it "not applied, a kit prompt change leaves the kit list and built prompt as they were" do
    dir = install("probe", source(prompt: "OLD"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEW"))

    reload(value, "probe")

    expect(value.toolkit_kits.fetch("coding").prompt).to eq("OLD")
    expect(value.toolkit_explained.resolved.prompt).to eq("OLD")
  end

  it "does not ask for a description-only change on the session's own kit" do
    old = source
    dir = install("probe", old)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    new_text = source(prompt: "OLD", description: "changed")
    File.write(File.join(dir, "plugin.rb"), new_text)

    expect(reload(value, "probe")[:confirm]).to be_nil
    expect(reload(value, "probe")[:output]).to include("already running")
  end

  it "does not ask when the session is on another kit, and the swapped kit is used after /toolkit coding" do
    dir = install("probe", source(prompt: "OLD"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEW"))

    expect(reload(value, "probe")[:confirm]).to be_nil
    expect(value.toolkit_kits.fetch("coding").prompt).to eq("NEW")
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.toolkit_explained.resolved.prompt).to eq("NEW")
  end

  it "names declared and left-out tools when the session's kit add/remove changes" do
    dir = install("probe", source(add: ["web_fetch"], remove: ["execute"]))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(add: ["delegate"], remove: ["read"]))

    answer = reload(value, "probe")

    expect(answer[:output]).to include("declares delegate", "leaves out web_fetch")
  end

  it "adds a child warning only when a running child exists" do
    dir = install("probe", source(prompt: "NEW"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEWER"))
    allow(Samagotchi::Tools::Delegate).to receive(:running_children).and_return([double])

    question = reload(value, "probe")[:output]
    expect(question).not_to include("Delegates and children keep", "..")

    hash = hash(source(prompt: "NEWER"))[0, 8]
    applied = reload(value, "probe --to #{hash} --yes")[:output]
    expect(applied).to end_with("Delegates and children keep the kits they started with.")

    allow(Samagotchi::Tools::Delegate).to receive(:running_children).and_return([])
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEWEST"))
    expect(reload(value, "probe")[:output]).not_to include("Delegates and children keep")
  end

  it "does not ask before the session has a model reply" do
    old = source
    dir = install("probe", old)
    value = engine(with_reply: false)
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEW"))

    expect(reload(value, "probe")[:confirm]).to be_nil
  end

  it "asks once when a tool and the session's kit change together" do
    old = source(add: ["send_note"])
    dir = install("probe", old)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEW", add: ["delegate"]))

    answer = reload(value, "probe")

    expect(answer[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(answer[:output]).to include("changes toolkit coding")
  end

  it "asks when the kit change cannot be read (kit_change raises), and logs plugin_reload_kit_change_failed" do
    dir = install("probe", source(prompt: "OLD"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEW"))
    binding = value.instance_variable_get(:@toolkit_binding)
    allow(binding).to receive(:plugin_kit_change).and_raise(Samagotchi::Toolkit::Unresolved, "kit facts unavailable")
    allow(Samagotchi::Log).to receive(:warn)

    answer = reload(value, "probe")

    expect(answer[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(Samagotchi::Log).to have_received(:warn).with(
      :plugins, "plugin_reload_kit_change_failed",
      bundle: "probe", error: "Samagotchi::Toolkit::Unresolved", msg: "kit facts unavailable"
    )
  end

  it "--to --yes still refuses a version whose kit base does not resolve" do
    install("base", source(kit_name: "basekit"))
    dir = install("probe", source.gsub('base: "lean"', 'base: "basekit"'))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    new_text = source(prompt: "NEW").gsub('base: "lean"', 'base: "basekit"')
    File.write(File.join(dir, "plugin.rb"), new_text)

    asked = reload(value, "probe")
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    value.instance_variable_get(:@toolkit_binding).plugin_kits.swap_bundle("base", [])

    refused = reload(value, "probe --to #{hash(new_text)[0, 8]} --yes")

    expect(refused[:status]).to eq(:error)
    expect(refused[:output]).to include("probe not reloaded: toolkit coding: no toolkit named basekit")
  end

  it "after a kit-only switch the after-switch line says the toolkit changed, and the prompt is built once by the next turn" do
    dir = install("probe", source(prompt: "OLD"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    value.system_prompt
    builder = value.instance_variable_get(:@prompt_builder)
    allow(builder).to receive(:build_prompt).and_call_original
    new_text = source(prompt: "NEW")
    File.write(File.join(dir, "plugin.rb"), new_text)

    asked = reload(value, "probe")
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    switched = reload(value, "probe --to #{hash(new_text)[0, 8]} --yes")

    expect(switched[:output]).to include("This session's toolkit changed")
    expect(builder).not_to have_received(:build_prompt)
    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.system_prompt).to include("NEW")
    expect(builder).to have_received(:build_prompt).once
  end

  it "a dropped kit: the next turn declares full and warns once" do
    dir = install("probe", source)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    expect(value.send(:apply_toolkit!, session)).to be(true)
    new_text = "class Plugin; def register(chi); end; end\n"
    File.write(File.join(dir, "plugin.rb"), new_text)
    allow(Samagotchi::Log).to receive(:warn)

    asked = reload(value, "probe")
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(reload(value, "probe --to #{hash(new_text)[0, 8]} --yes")[:status]).to eq(:ok)

    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.toolkit_explained.resolved.everything?).to be(true)
    expect(value.send(:apply_toolkit!, session)).to be(false)
    expect(Samagotchi::Log).to have_received(:warn).with(
      :config, "toolkit_unresolved", message: a_string_including("coding: no toolkit named coding", "declares every tool (full)")
    ).once
  end

  it "a test bundle with a kit: in, edit, back, out each ask with the session on its kit; none ask when not on it" do
    dir = folder("trial", source(prompt: "OLD"))
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    from = "trial --from #{dir}"

    asked = reload(value, from)
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(reload(value, asked[:confirm].line.delete_prefix("/reload "))[:status]).to eq(:ok)

    edited = source(prompt: "NEW")
    File.write(File.join(dir, "plugin.rb"), edited)
    asked = reload(value, from)
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(reload(value, asked[:confirm].line.delete_prefix("/reload "))[:status]).to eq(:ok)

    asked = reload(value, "trial --back")
    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(reload(value, asked[:confirm].line.delete_prefix("/reload "))[:status]).to eq(:ok)

    expect(reload(value, "trial --out")[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(reload(value, "trial --out --yes")[:status]).to eq(:ok)

    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    expect(reload(value, from)[:confirm]).to be_nil
    File.write(File.join(dir, "plugin.rb"), source(prompt: "NEWER"))
    expect(reload(value, from)[:confirm]).to be_nil
    expect(reload(value, "trial --back")[:confirm]).to be_nil
    expect(reload(value, "trial --out")[:confirm]).to be_nil
  end

  it "a bundle installed since the start: /reload NAME adds its kit and /toolkit NAME then works" do
    value = engine
    session.toolkit = nil
    install("late", source(kit_name: "latekit", add: ["send_note"]))

    answer = reload(value, "late")

    expect(answer[:status]).to eq(:ok)
    expect(answer[:output]).to include("installed after this session started")
    expect(value.toolkit_kits.fetch("latekit").source).to eq("late")

    allow(value).to receive(:history?).and_return(false)
    command = Samagotchi::ToolkitCommand.new(engine: value, save: ->(*) {})
    output, changed, confirm = command.run("latekit")

    expect(changed).to be(true)
    expect(confirm).to be_nil
    expect(output).to include("toolkit: latekit")
    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.toolkit_explained.resolved.added).to include("send_note")
  end

  it "a kit that names a tool the same reload adds resolves it at the next turn; one question" do
    dir = install("probe", source)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    expect(value.send(:apply_toolkit!, session)).to be(true)
    new_text = <<~RUBY
      class Plugin
        def register(chi)
          chi.toolkit("coding", base: "lean", add: ["probe_added"])
          chi.tool("probe_added", "Test tool", params: { input: { type: "string" } }) { |_args, _ctx| "ok" }
        end
      end
    RUBY
    File.write(File.join(dir, "plugin.rb"), new_text)
    allow(Samagotchi::CacheConfirm).to receive(:ask).and_call_original

    asked = reload(value, "probe")

    expect(asked[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(Samagotchi::CacheConfirm).to have_received(:ask).once
    expect(reload(value, "probe --to #{hash(new_text)[0, 8]} --yes")[:status]).to eq(:ok)
    expect(value.send(:apply_toolkit!, session)).to be(true)
    expect(value.toolkit_explained.resolved.added).to include("probe_added")
    expect(value.toolkit_explained.declared.map(&:name)).to include("probe_added")
  end

  it "asks before taking out a bundle whose kit this session uses" do
    dir = folder("trial", source)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    allow(value).to receive(:history?).and_return(false)
    reload(value, "trial --from #{dir}")
    allow(value).to receive(:history?).and_return(true)

    answer = reload(value, "trial --out")

    expect(answer[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
  end

  it "loads an invalid kit at session start and keeps the normal fallback" do
    install("probe", source.gsub('base: "lean"', 'base: "missing"'))
    value = Samagotchi::Engine.new(client: client)

    expect(value.plugin_runtime.record("probe")).not_to be_nil
    expect(value.toolkit_kits).to have_key("coding")
  end

  it "refuses a kit whose base no longer resolves with the full reload words" do
    old = source
    dir = install("probe", old)
    value = engine
    File.write(File.join(dir, "plugin.rb"), source.gsub('base: "lean"', 'base: "missing"'))

    answer = reload(value, "probe")
    expect(answer[:status]).to eq(:error)
    expect(answer[:output]).to include("toolkit coding", "no toolkit named missing")
    expect(value.toolkit_kits.key?("coding")).to be(true)
  end

  it "asks when a version drops the session's kit and keeps the saved name" do
    dir = install("probe", source)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), "class Plugin; def register(chi); end; end\n")

    answer = reload(value, "probe")

    expect(answer[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(answer[:output]).to include("declares every tool (full)")
    expect(session.toolkit.name).to eq("coding")
  end

  it "asks for a renamed kit on the old name, and not for a session on neither" do
    dir = install("probe", source)
    value = engine
    session.toolkit = Samagotchi::Toolkit.new(name: "coding")
    File.write(File.join(dir, "plugin.rb"), source(kit_name: "build"))

    expect(reload(value, "probe")[:confirm]).to be_a(Samagotchi::CacheConfirm::Confirm)
    session.toolkit = Samagotchi::Toolkit.new(name: "lean")
    expect(reload(value, "probe")[:confirm]).to be_nil
  end
end
