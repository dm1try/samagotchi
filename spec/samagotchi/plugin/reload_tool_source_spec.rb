# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

RSpec.describe "Plugin tool source reload" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-tool-source-") }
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

  def plugin_source(bundle, version, groups: ["alpha"], declared_tool: nil)
    body = groups.map do |group|
      <<~RUBY
        source.publish([Samagotchi::Tools::ToolIndex::Group.new(
          name: #{group.inspect}, summary: #{version.inspect},
          tools: [Samagotchi::Tools::ToolIndex::Tool.new(
            group: #{group.inspect}, name: "echo", description: "Searchable echo",
            acts_as: "#{group}_echo"
          )]
        )])
      RUBY
    end.join
    <<~RUBY
      class Plugin
        def register(chi)
          source = chi.tool_source(
            label: #{bundle.inspect},
            call: ->(tool, _args, _ctx) { "#{version}:\#{tool.name}" },
            acts_as: ->(group, tool) { "\#{group}_\#{tool}" }
          )
          #{body}
          #{"chi.tool(#{declared_tool.inspect}, 'declared', params: { value: { type: 'string' } }) { 'declared' }" if declared_tool}
        end
      end
    RUBY
  end

  def write_bundle(dir, name, source)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"),
               YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    dir
  end

  def install(name, source)
    dir = File.join(tmpdir, "src-#{name}")
    write_bundle(dir, name, source)
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true, dev: true).run
    dir
  end

  def test_bundle(name, source) = write_bundle(File.join(tmpdir, "test-#{name}"), name, source)

  def build_engine
    @engine = Samagotchi::Engine.new(client: client)
  end

  def reload(engine, line)
    Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
  end

  def call_tool(engine, group)
    tools = engine.instance_variable_get(:@tools)
    surface = Samagotchi::Tools::ToolSurface.for(tools)
    turn = Samagotchi::TurnContext.none(surface: surface)
    tools["call_tool"].handler.call(
      { name: "call_tool", args: { "tool" => "#{group}/echo", "args" => {} } },
      Samagotchi::KernelLoop::ToolContext.new(engine.instance_variable_get(:@kernel), turn)
    )
  end

  def find_tools(engine, query)
    tools = engine.instance_variable_get(:@tools)
    surface = Samagotchi::Tools::ToolSurface.for(tools)
    turn = Samagotchi::TurnContext.none(surface: surface)
    tools["find_tools"].handler.call(
      { name: "find_tools", args: { "query" => query } },
      Samagotchi::KernelLoop::ToolContext.new(engine.instance_variable_get(:@kernel), turn)
    )
  end

  def source_for(engine, group)
    engine.instance_variable_get(:@tool_index).send(:source_of, group)
  end

  it "after a reload source_of(group) is the new source and call_tool runs the new version's call" do
    dir = install("probe", plugin_source("probe", "v1"))
    engine = build_engine
    old_source = source_for(engine, "alpha")
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2"))

    expect(reload(engine, "probe")[1]).to eq(:ok)

    expect(source_for(engine, "alpha")).not_to be(old_source)
    expect(call_tool(engine, "alpha")).to eq("v2:echo")
  end

  it "find_tools' description and the declared group names are the same before and after a reload, and the prompt is not rebuilt" do
    dir = install("probe", plugin_source("probe", "v1"))
    engine = build_engine
    before_description = engine.instance_variable_get(:@tools)["find_tools"].schema[:description]
    source = source_for(engine, "alpha")
    before_groups = source.declared_groups
    engine.system_prompt
    builder = engine.instance_variable_get(:@prompt_builder)
    allow(builder).to receive(:build_prompt).and_call_original
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2"))

    expect(reload(engine, "probe")[1]).to eq(:ok)

    expect(engine.instance_variable_get(:@tools)["find_tools"].schema[:description]).to eq(before_description)
    expect(source_for(engine, "alpha").declared_groups).to eq(before_groups)
    expect(builder).not_to have_received(:build_prompt)
  end

  it "a new version that publishes a new group: find_tools finds it, and it has no line in the description" do
    dir = install("probe", plugin_source("probe", "v1"))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2", groups: %w[alpha beta], declared_tool: nil))

    expect(reload(engine, "probe")[1]).to eq(:ok)

    expect(find_tools(engine, "beta")).to include("beta/echo")
    expect(engine.instance_variable_get(:@tools)["find_tools"].schema[:description]).not_to include("- beta:")
  end

  it "a cache question not applied keeps the old source serving call_tool" do
    dir = install("probe", plugin_source("probe", "v1", declared_tool: "old_tool"))
    engine = build_engine
    allow(engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2", declared_tool: "new_tool"))

    answer = reload(engine, "probe")

    expect(answer[3]).to be_a(Samagotchi::CacheConfirm::Confirm)
    expect(call_tool(engine, "alpha")).to eq("v1:echo")
  end

  it "a switch that raises after the tool source step puts the old source back" do
    dir = install("probe", plugin_source("probe", "v1"))
    engine = build_engine
    old_source = source_for(engine, "alpha")
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2"))
    allow(engine.instance_variable_get(:@hooks)).to receive(:swap_bundle).and_raise("hook swap broke")

    answer = reload(engine, "probe")

    expect(answer[1]).to eq(:error)
    expect(source_for(engine, "alpha")).to be(old_source)
    expect(call_tool(engine, "alpha")).to eq("v1:echo")
  end

  it "--out removes the source's groups, and call_tool on one says what it says for a group no source has" do
    engine = build_engine
    folder = test_bundle("probe", plugin_source("probe", "test"))
    expect(reload(engine, "probe --from #{folder}")[1]).to eq(:ok)

    expect(reload(engine, "probe --out")[1]).to eq(:ok)

    expect(source_for(engine, "alpha")).to be_nil
    expect(call_tool(engine, "alpha")).to eq("Error: no tool alpha/echo. Search with find_tools.")
  end

  it "a first --from of a test bundle with a tool source makes its groups searchable and callable" do
    engine = build_engine
    folder = test_bundle("probe", plugin_source("probe", "test"))

    expect(reload(engine, "probe --from #{folder}")[1]).to eq(:ok)

    expect(find_tools(engine, "alpha")).to include("alpha/echo")
    expect(call_tool(engine, "alpha")).to eq("test:echo")
  end

  it "--back to the kept version serves the kept version's source" do
    dir = install("probe", plugin_source("probe", "v1"))
    engine = build_engine
    File.write(File.join(dir, "plugin.rb"), plugin_source("probe", "v2"))
    expect(reload(engine, "probe")[1]).to eq(:ok)

    expect(reload(engine, "probe --back")[1]).to eq(:ok)

    expect(call_tool(engine, "alpha")).to eq("v1:echo")
  end

  it "a bundle installed since the start (J2) with a tool source is searchable after /reload NAME" do
    engine = build_engine
    install("later", plugin_source("later", "late"))

    expect(reload(engine, "later")[1]).to eq(:ok)

    expect(find_tools(engine, "alpha")).to include("alpha/echo")
    expect(call_tool(engine, "alpha")).to eq("late:echo")
  end
end
