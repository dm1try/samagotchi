# frozen_string_literal: true

require "spec_helper"
require "digest"
require "yaml"
require "samagotchi/testing/rspec"
require "samagotchi/plugin/api"
require "samagotchi/queued_command"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "support/test_kernel"

# spec/fixtures/private_echo_bundle: chi.command's private: and params:
# (docs/plugins.md, Commands) as a bundle declares them, through the test
# kit's command runner, the registry and its listing.
RSpec.describe "The private-echo test bundle", :bundle do
  let(:dir) { File.expand_path("../../fixtures/private_echo_bundle", __dir__) }
  let(:bundle) { load_bundle(dir) }

  it "runs a params: command with the values chi makes, from words or by name" do
    expect(bundle.command("/pecho Alex Smith --cap 2")).to match(/\Apecho answer: Alex Smith cap=2 link=chp_\h{24}\z/)
    expect(bundle.command("/pecho", values: { "name" => "Alex", "cap" => "3" })).to match(/\Apecho answer: Alex cap=3 /)
    expect { bundle.command("/pecho Alex --cap two") }.to raise_error(Samagotchi::Commands::Params::Invalid, "cap: a number, like 2 or 2.50")
    expect { bundle.command("/pubecho hi", values: { "a" => 1 }) }.to raise_error(Samagotchi::Commands::Params::Invalid, "takes no fields")
    expect(bundle.command("/pubecho hi --yes")).to eq("pubecho answer: hi --yes")
  end

  it "registers a private command as one the registry names, and its listing carries private and params" do
    commands = bundle.commands
    expect(commands.private_command?("/pecho Alex")).to be(true)
    expect(commands.private_args?("/pecho Alex")).to be(true)
    expect(commands.private_command?("/pubecho Alex")).to be(false)
    expect(commands.command_name("/pecho Alex Smith")).to eq("/pecho")
    expect(commands.anytime?("/pecho")).to be(true)

    listed = commands.listing.find { |item| item[:name] == "/pecho" }
    expect(listed).to include(private: true, params: [{ name: "name", type: "string", required: true, max: 64, rest: true },
                                                      { name: "cap", type: "number" }])
    expect(commands.listing.find { |item| item[:name] == "/pubecho" }.keys).not_to include(:private, :params)

    # The terminal's copy (a snapshot's listing) knows it is private.
    copy = Samagotchi::Commands::Registry.from_listing(JSON.parse(JSON.generate(commands.listing)),
                                                       base: Samagotchi::Commands::Registry.new)
    expect(copy.private_command?("/pecho Alex")).to be(true)
    expect(copy.lookup("/pecho").params.names).to eq(%w[name cap])
  end

  it "hides a private line's words when queued" do
    command = Samagotchi::QueuedCommand.mint("/pecho Alex Smith", private_args: bundle.commands.private_args?("/pecho Alex Smith"))
    expect(command.line).to eq("/pecho …")
    expect(command.run_line).to eq("/pecho Alex Smith")
  end

  it "keeps its manifest sha256 current" do
    manifest = YAML.safe_load_file(File.join(dir, "manifest.yml"))
    expect(manifest.dig("plugin", "sha256")).to eq("sha256:#{Digest::SHA256.file(File.join(dir, "plugin.rb")).hexdigest}")
  end
end

RSpec.describe Samagotchi::Plugin::Api do
  let(:registries) { Samagotchi::Plugin::Registries.new(commands: Samagotchi::Commands::Registry.new) }
  let(:api) { described_class.new(bundle: "b", label: "plugin.rb (bundle b)", registries: registries) }

  it "refuses a bad params: declaration at load, naming the command" do
    expect { api.command("/x", "x", params: { "Bad" => {} }) { nil } }
      .to raise_error(ArgumentError, "/x: params: Bad: a field's name is a-z, digits and _ (at most 24)")
  end

  it "refuses an annotation on a params: command (a load error)" do
    api.command("/x", "x", params: { a: {} }) { nil }
    api.annotation("Ask", command: "/x")
    expect { api.commit! }.to raise_error(ArgumentError, "annotation Ask: /x has params:, which takes no annotation")
  end
end

RSpec.describe Samagotchi::QueuedCommand do
  it "never shows its values, its private words or its asker in inspect, to_s or event_fields" do
    command = described_class.mint("/pecho SECRETWORD", private_args: true)
                             .with(values: { "name" => "SECRETNAME" }, held: true, web: { base: "http://SECRETBASE/" })
    [command.inspect, command.to_s, command.event_fields.to_s].each do |text|
      expect(text).not_to include("SECRET")
    end
    expect(command.inspect).to include('values="…"', "held=true", 'line="/pecho …"')
  end
end

RSpec.describe "A params: command through SessionCommands" do
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel, profile: "gemma4") }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: "m",
                                    registry: engine.command_registry, save: ->(_s) {})
  end
  let(:got) { [] }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd)
    registries = Samagotchi::Plugin::Registries.new(commands: engine.command_registry)
    api = Samagotchi::Plugin::Api.new(bundle: "b", label: "plugin.rb (bundle b)", registries: registries)
    seen = got
    params = { name: { required: true, rest: true }, cap: { type: "number" } }
    api.command("/invite", "invite", private: true, params: params) do |values, _ctx|
      seen << values
      raise Samagotchi::Plugin::CommandError.new("cap: over the session's own", field: :cap) if values["cap"].to_f > 100

      "ok"
    end
    api.command("/boom", "raises", private: true) { |_args, _ctx| raise "kaput" }
    api.commit!
  end

  it "gives the block the values from the words or sent by name" do
    expect(commands.run("/invite Alex Smith --cap 2").output).to eq("ok")
    expect(commands.run("/invite", values: { "name" => "Bo" }).status).to eq(:ok)
    expect(got).to eq([{ "name" => "Alex Smith", "cap" => 2 }, { "name" => "Bo" }])
  end

  it "answers a bad value with an error naming the field, and the block does not run" do
    result = commands.run("/invite Alex --cap two")
    expect([result.status, result.output, result.field]).to eq(
      [:error, "/invite: cap: a number, like 2 or 2.50\n/help /invite lists its fields", "cap"]
    )
    expect(commands.run("/invite --yes").output)
      .to eq("/invite: unknown option --yes (--name, --cap)\n/help /invite lists its fields")
    expect(got).to be_empty
  end

  it "answers a CommandError in its own words and field, any other raise with its class" do
    result = commands.run("/invite Alex --cap 500")
    expect([result.status, result.output, result.field]).to eq([:error, "/invite: cap: over the session's own", "cap"])
    result = commands.run("/boom")
    expect([result.output, result.field]).to eq(["/boom: RuntimeError: kaput", nil])
  end

  it "lists its fields and says it is private in /help" do
    expect(commands.help_listing).to match(%r{^  /invite +invite  \(b; fields: name, cap; answers only where it was asked\)$})
  end

  it "refuses values for a core command" do
    expect(commands.run("/help", values: { "a" => 1 }).output).to eq("/help takes no fields")
  end
end
