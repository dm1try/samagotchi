# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"
require "samagotchi/plugin/api"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "support/test_kernel"

# ctx.grants' gate (decision l, docs/plugins.md Grants): invite, set_cap
# and revoke run only in a private command's handler. The kit marks a
# private command's handler as chi does (Testing::Bundle#command), and a
# tool, a hook or a public command are refused, as in a worker.
RSpec.describe "The grants-gate test bundle", :bundle do
  let(:bundle) { load_bundle(File.expand_path("../../fixtures/grants_gate_bundle", __dir__)) }
  let(:refused) { "refused: ctx.grants.invite runs only in a private command (chi.command … private: true)" }

  it "invites from a private command only; a public command, a tool and a hook are refused, list works from a hook" do
    expect(bundle.command("/ginvite")).to eq("invited: #{Samagotchi::Testing::GrantsDouble::LINK[0, 10]}")
    expect(bundle.command("/gpublic")).to eq(refused)
    expect(bundle.tool("gate_invite").to_s).to include(refused)
    event = bundle.fire(:after_turn)
    expect(event).to include(invite: refused, listed: ["Mallory"])

    expect(bundle.recorder.grants.calls.map(&:first)).to eq([:invite])
    expect(Samagotchi::Plugin.in_private_command?).to be(false)
  end
end

RSpec.describe "A private command's mark through SessionCommands" do
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel, profile: "gemma4") }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: "m",
                                    registry: engine.command_registry, save: ->(_s) {})
  end
  let(:seen) { [] }

  before do
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd)
    api = Samagotchi::Plugin::Api.new(bundle: "b", label: "plugin.rb (bundle b)",
                                      registries: Samagotchi::Plugin::Registries.new(commands: engine.command_registry))
    marks = seen
    api.command("/pmark", "private", private: true) { |_args, _ctx| (marks << Samagotchi::Plugin.in_private_command?) && "ok" }
    api.command("/pubmark", "public") { |_args, _ctx| (marks << Samagotchi::Plugin.in_private_command?) && "ok" }
    api.command("/pboom", "private, raises", private: true) { |_args, _ctx| raise "kaput" }
    api.commit!
  end

  it "runs a private command's handler marked, a public one's not, and leaves no mark after a raise" do
    commands.run("/pmark")
    commands.run("/pubmark")
    expect(commands.run("/pboom").output).to eq("/pboom: RuntimeError: kaput")

    expect(seen).to eq([true, false])
    expect(Samagotchi::Plugin.in_private_command?).to be(false)
  end
end
