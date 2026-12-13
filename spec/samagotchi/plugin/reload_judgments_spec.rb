# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"
require "samagotchi/testing/judgments"

RSpec.describe "Plugin judgments reload" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-judgments-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after do
    @engine&.shutdown
    FileUtils.rm_rf(tmpdir)
  end

  def plugin_source(body)
    <<~RUBY
      class Plugin
        def register(chi)
          #{body}
        end
      end
    RUBY
  end

  def judgment(text, callable: false)
    questions = %({ "q" => { type: "noul", instructions: #{text.inspect} } })
    questions = "->(_ctx) { #{questions} }" if callable
    %(chi.judgment "progress", questions: #{questions})
  end

  def write_bundle(dir, name, source)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def install(name, source)
    dir = write_bundle(File.join(tmpdir, "src-#{name}"), name, source)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def edit(dir, source) = File.write(File.join(dir, "plugin.rb"), source)
  def build_engine = @engine = Samagotchi::Engine.new(client: client)
  def registry = @engine.instance_variable_get(:@judgments)
  def declaration(name = "thing.progress") = registry.instance_variable_get(:@declarations)[name]
  def reload(line) = Samagotchi::ReloadCommand.new(engine: @engine).run(line, confirm: true, user_ui: true)

  def fake_judge
    fake = Samagotchi::Testing::Judgments.new({ session_id: "session", model_name: "test", scratch: false, turn_author: nil })
    layer = fake.layer
    %i[@settings @client_for @runs @where @side @participant].each do |ivar|
      registry.instance_variable_set(ivar, layer.instance_variable_get(ivar))
    end
    fake.answer("thing.progress", noul: 0.9)
    fake
  end

  it "reloads a plugin with a judgment and the next ask uses the new questions" do
    dir = install("thing", plugin_source(judgment("old")))
    build_engine
    fake = fake_judge
    edit(dir, plugin_source(judgment("new")))
    expect(reload("thing")[1]).to eq(:ok)
    registry.judge("thing.progress", state: "s")
    expect(fake.asks.last.questions.map(&:instructions)).to eq(["new"])
  end

  it "a comment-only edit reloads, keeps the judgment declared and says nothing about it" do
    source = plugin_source(judgment("old"))
    dir = install("thing", source)
    build_engine
    edit(dir, "#{source}\n# edit\n")
    output, status = reload("thing")
    expect(status).to eq(:ok)
    expect(registry).to be_declared("thing.progress")
    expect(output).not_to include("asks new questions from now on")
  end

  it "a changed question adds the full name to the new questions line and agent note" do
    dir = install("thing", plugin_source(judgment("old")))
    build_engine
    allow(@engine).to receive(:plugin_note)
    edit(dir, plugin_source(judgment("new")))
    output, status = reload("thing")
    sentence = "Its judgment thing.progress asks new questions from now on; chi judgments ls counts them as a new digest."
    expect(status).to eq(:ok)
    expect(output.scan(sentence).size).to eq(1)
    expect(@engine).to have_received(:plugin_note).with(include(sentence))
  end

  it "reloads callable questions, asks the new callable and adds no changed line" do
    dir = install("thing", plugin_source(judgment("old", callable: true)))
    build_engine
    fake = fake_judge
    edit(dir, plugin_source(judgment("new", callable: true)))
    output, status = reload("thing")
    expect(status).to eq(:ok)
    registry.judge("thing.progress", state: "s")
    expect(fake.asks.last.questions.map(&:instructions)).to eq(["new"])
    expect(output).not_to include("asks new questions from now on")
  end

  it "a version that adds a judgment declares it" do
    dir = install("thing", plugin_source(""))
    build_engine
    edit(dir, plugin_source(judgment("new")))
    expect(reload("thing")[1]).to eq(:ok)
    expect(registry).to be_declared("thing.progress")
  end

  it "a dropped judgment warns once without repeating a startup warning" do
    config = File.join(tmpdir, "config", "samagotchi", "config.yml")
    File.write(config, YAML.dump("system_one" => { "judgments" => { "thing.progress" => { "mode" => "on" }, "missing.x" => { "mode" => "on" } } }))
    dir = install("thing", plugin_source(judgment("old")))
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    build_engine
    edit(dir, plugin_source(""))
    expect(reload("thing")[1]).to eq(:ok)
    expect(registry).not_to be_declared("thing.progress")
    expect(Samagotchi::Log).to have_received(:warn).with(:config, "judgment_undeclared", judgment: "thing.progress").once
    edit(dir, plugin_source(judgment("new").sub('"progress"', '"other"')))
    expect(reload("thing")[1]).to eq(:ok)
    expect(registry).to be_declared("thing.other")
    expect(Samagotchi::Log).to have_received(:warn).with(:config, "judgment_undeclared", judgment: "thing.progress").once
    expect(Samagotchi::Log).to have_received(:warn).with(:config, "judgment_undeclared", judgment: "missing.x").once
  end

  it "a build that raises leaves the old declaration live" do
    dir = install("thing", plugin_source(judgment("old")))
    build_engine
    old = declaration
    edit(dir, plugin_source("#{judgment("new")}; raise 'build broke'"))
    output, status = reload("thing")
    expect(status).to eq(:error)
    expect(output).to match(/\Athing not reloaded: RuntimeError: build broke .*; still running \h{8}\z/)
    expect(declaration).to equal(old)
  end

  it "a later Swap step that raises puts the old declarations back" do
    dir = install("thing", plugin_source(judgment("old")))
    build_engine
    old = declaration
    edit(dir, plugin_source(judgment("new")))
    allow(@engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hook broke")
    outcome = @engine.reload_plugin("thing", ask: ->(_) {})
    expect(outcome).to have_attributes(kind: :failed, detail: include("hook broke"))
    expect(declaration).to equal(old)
  end

  it "a judge_later in flight ends with the old questions, block and digests" do
    path = File.join(tmpdir, "block-result")
    make_source = lambda do |version|
      plugin_source(<<~RUBY)
        #{judgment(version)}
        chi.command("/ask", "ask") do |_args, ctx|
          ctx.judge_later("progress", state: "s") { |result| File.write(#{path.inspect}, "#{version}:\#{result.p}") }
          nil
        end
      RUBY
    end
    dir = install("thing", make_source.call("old"))
    build_engine
    fake = fake_judge
    entered = Queue.new
    release = Queue.new
    fake.answer("thing.progress") { |_| entered << true; release.pop; { noul: 0.9 } }
    old_digests = Samagotchi::SystemOne::Runs.digests(declaration.questions)
    @engine.command_registry.lookup("/ask").handler.call("")
    wait_for("the old ask") { !entered.empty? }
    edit(dir, make_source.call("new"))
    expect(reload("thing")[1]).to eq(:ok)
    release << true
    join!(registry.instance_variable_get(:@side).thread("thing.progress"), "the old judgment")
    expect(File.read(path)).to eq("old:0.9")
    expect(fake.asks.last.questions.map(&:instructions)).to eq(["old"])
    expect(fake.runs("thing.progress").last).to include(old_digests)
    fake.answer("thing.progress", noul: 0.8)
    registry.judge("thing.progress", state: "next")
    expect(fake.asks.last.questions.map(&:instructions)).to eq(["new"])
  ensure
    release << true if release
    fake&.wait
  end

  it "another bundle's judgment is untouched" do
    dir = install("thing", plugin_source(judgment("old")))
    install("thing-other", plugin_source(judgment("other")))
    build_engine
    other = declaration("thing-other.progress")
    edit(dir, plugin_source(judgment("new")))
    expect(reload("thing")[1]).to eq(:ok)
    expect(declaration("thing-other.progress")).to equal(other)
  end

  it "--out takes a test bundle's judgments out and --back puts them back" do
    build_engine
    dir = write_bundle(File.join(tmpdir, "test-thing"), "thing", plugin_source(judgment("old")))
    expect(reload("thing --from #{dir}")[1]).to eq(:ok)
    expect(reload("thing --out")[1]).to eq(:ok)
    expect(registry).not_to be_declared("thing.progress")
    expect(reload("thing --back")[1]).to eq(:ok)
    expect(registry).to be_declared("thing.progress")
  end

  it "reloads an edited copy of the shipped check-in bundle" do
    source = File.expand_path("../../../lib/samagotchi/bundles/check-in", __dir__)
    dir = File.join(tmpdir, "check-in")
    FileUtils.cp_r(source, dir)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: "check-in", scope: "system", strict: false, force: true, dev: true).run
    build_engine
    path = File.join(dir, "plugin.rb")
    text = File.read(path).sub("Is this turn still making progress toward what the user asked?", "Is this turn going anywhere useful?")
    File.write(path, text)
    expect(reload("check-in")[1]).to eq(:ok)
    expect(declaration("check-in.progress").questions.map(&:instructions)).to include("Is this turn going anywhere useful?")
  end

  it "loads a judgment bundle installed after the Engine started" do
    build_engine
    install("thing", plugin_source(judgment("new")))
    expect(reload("thing")[1]).to eq(:ok)
    expect(registry).to be_declared("thing.progress")
  end
end
