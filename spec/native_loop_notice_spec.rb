# frozen_string_literal: true

require "yaml"
require "samagotchi/native_loop_notice"
require "samagotchi/host_registry"
require "samagotchi/session"
require "samagotchi/engine"
require_relative "support/fake_provider_server"

# The line a session on the native loop gets: that it will be removed, and
# exactly what to write in config.yml instead.
RSpec.describe Samagotchi::NativeLoopNotice, :native_loop_notice do
  let(:said) { [] }
  let(:session) { Struct.new(:id).new("s1") }
  let(:notice) { described_class.new(session: -> { session }, notify: ->(*line) { said << line }) }

  # config.yml with +data+, and the notices of one turn on +model+.
  def turn_on(model, data)
    write_config(data)
    said.clear
    notice.turn_started(Samagotchi::HostRegistry.new.resolve(model))
    said.map(&:first)
  end

  def write_config(data)
    path = Samagotchi::ConfigFile.global_path
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, YAML.dump(data))
  end

  around do |example|
    Dir.mktmpdir("chi-notice") { |dir| with_env("XDG_CONFIG_HOME" => dir) { example.run } }
  end

  # The settings the line names, as config.yml would hold them.
  def advised(line) = line[/this session uses: (.*) in config\.yml, then restart the session\z/, 1]

  it "names the setting under the host's entry, once per session and host" do
    hosts = { "hosts" => { "box" => { "host" => "box.test" }, "old" => { "host" => "old.test", "api" => "llama_cpp" } } }

    expect(turn_on("box:m", hosts)).to eq(["a later release removes chi's old way to talk to llama.cpp, which this session uses: " \
                                           "set api: openai under hosts.box in config.yml, then restart the session"])
    expect(said.first.drop(1)).to eq([:warn, "config"])
    expect(turn_on("box:m", hosts)).to be_empty
    expect(advised(turn_on("old:m", hosts).first)).to eq("set api: openai under hosts.old")

    session.id = "s2"
    expect(turn_on("box:m", hosts).size).to eq(1)
  end

  it "says nothing on a chat host" do
    hosts = { "hosts" => { "box" => { "host" => "box.test", "api" => "openai" }, "claude" => { "api" => "anthropic" } } }

    expect(turn_on("box:m", hosts) + turn_on("claude:m", hosts)).to be_empty
  end

  it "gives the whole entry for the host made from server:, and it works as written" do
    line = advised(turn_on("m", { "server" => { "host" => "192.168.1.9", "port" => 8081 } }).first)
    expect(line).to eq("add default: {host: 192.168.1.9, port: 8081, api: openai} under hosts:")

    write_config("hosts" => YAML.safe_load(line[/default: \{.*\}/]))
    expect(Samagotchi::HostRegistry.new.resolve("m").entry)
      .to have_attributes(name: "default", api: :openai, openai_base_url: "http://192.168.1.9:8081/v1")
  end

  it "gives a url its /v1, and control_tokens on a host that counts as remote" do
    hosts = { "hosts" => { "a" => { "url" => "https://llama.example" }, "b" => { "url" => "http://10.0.0.5:8081/v1/" },
                           "c" => { "url" => "https://llama.example/v1", "control_tokens" => "keep" } } }

    expect(%w[a b c].map { |name| advised(turn_on("#{name}:m", hosts).first) })
      .to eq(["set api: openai, url: https://llama.example/v1, control_tokens: escape under hosts.a",
              "set api: openai under hosts.b", "set api: openai under hosts.c"])
  end

  it "never fails the turn" do
    broken = described_class.new(session: -> { session }, notify: ->(*) { raise "no" })

    expect { broken.turn_started(Samagotchi::HostRegistry.new.resolve("m")) }.not_to raise_error
  end

  it "reaches the user through the Engine as a turn's :hook_notice, in the first turn only" do
    server = FakeProviderServer.start
    FakeProviderServer.without_webmock do
      server.default("/completion", sse: %(data: {"content":"ok","stop":true}\n\n))
      write_config("hosts" => { "box" => { "host" => "127.0.0.1", "port" => server.port } })
      engine = Samagotchi::Engine.new(model_name: "box:qwen")
      engine.session_state_dir = Dir.mktmpdir("chi-state")
      chat = Samagotchi::Session.new_session(mode: "assist", model_name: "box:qwen", working_directory: Dir.pwd)
      lines = Array.new(2) do
        events = []
        engine.run_turn(chat, "hi", on_event: ->(event) { events << event })
        events.select { |event| event[:type] == :hook_notice }.map { |event| [event[:hook], event[:level]] }
      end

      expect(lines).to eq([[["config", :warn]], []])
    end
  ensure
    server.stop
  end
end
