# frozen_string_literal: true

require "spec_helper"
require "samagotchi/tools/builtins"
require "samagotchi/tools/builtin_calls"
require "samagotchi/kernel_loop"

# Plan D1: the plugin_reload built-in is thin: its arguments go to the
# session's Plugin::AgentSwitch (Services#plugin_switch).
RSpec.describe Samagotchi::Tools::PluginReload do
  it "answers not here without a seat (no plugins)" do
    expect(described_class.call({ content: "probe" }, switch: nil)).to eq("not here: this session loads no plugins")
  end

  it "maps the model's arguments and hands them, with the call's turn, to the seat" do
    call = Samagotchi::Tools::BuiltinCalls.build("plugin_reload", { "bundle" => " probe ", "from" => "~/work/probe", "back" => false })
    expect(call).to include(name: "plugin_reload", content: "probe", from: "~/work/probe", back: false)

    seat = double("switch")
    turn = Object.new
    allow(seat).to receive(:call).and_return("approved")
    services = Samagotchi::ToolHost::Services.none(plugin_switch: seat)
    kernel = Samagotchi::KernelLoop.new(client: instance_double(Samagotchi::Client), services: services)
    kctx = Samagotchi::ToolHost::ToolContext.new(kernel.tool_host, turn)
    handler = Samagotchi::Tools::Builtins::HANDLERS.fetch("plugin_reload")

    expect(handler.call(call, kctx)).to eq("approved")
    expect(seat).to have_received(:call).with(bundle: "probe", from: "~/work/probe", back: false, to: nil, out: nil, turn: turn)
  end
end
