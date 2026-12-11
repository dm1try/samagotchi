# frozen_string_literal: true

require "spec_helper"
require "samagotchi/testing/rspec"
require "samagotchi/toolkit"

# The coordinator bundle's kit with the peer bundles: it declares claude_send
# and codex_send where claude-peer or codex-peer is installed (their tool
# registered), and nothing of them where it isn't. Each shipped bundle loads
# into its own registry (chi's built-ins and that bundle's tools), so the
# real coordinator kit is resolved against each.
RSpec.describe "The coordinator toolkit and the peer bundles", :bundle do
  let(:kits) { Samagotchi::Toolkit.kits(plugins: shipped_bundle("coordinator").toolkits) }
  let(:coordinator) { Samagotchi::Toolkit.new(name: "coordinator").resolve(kits) }
  let(:lean) { Samagotchi::Toolkit.new(name: "lean").resolve(kits) }

  # What a turn declares, and every list the prompt names a tool in.
  def seen(registry, toolkit)
    surface = Samagotchi::Tools::ToolSurface.for(registry, toolkit: toolkit)
    { declared: registry.names(toolkit: toolkit),
      named: surface.left_out.keys + surface.removed + surface.stranded }
  end

  it "declares send_note and the tools that run children, with no peer bundle installed" do
    expect(seen(shipped_bundle("coordinator").tools, coordinator)[:declared])
      .to include("delegate", "delegate_result", "list_sessions", "send_note")
  end

  { "claude-peer" => "claude_send", "codex-peer" => "codex_send" }.each do |bundle, tool|
    it "declares #{tool} where #{bundle} is installed, which lean doesn't" do
      registry = shipped_bundle(bundle).tools
      expect(seen(registry, coordinator)[:declared]).to include(tool)
      expect(seen(registry, lean)[:declared]).not_to include(tool)
    end

    it "names #{tool} nowhere where #{bundle} isn't installed" do
      view = seen(shipped_bundle("coordinator").tools, coordinator)
      expect(view[:declared] + view[:named]).not_to include(tool)
    end
  end
end
