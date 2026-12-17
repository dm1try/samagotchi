# frozen_string_literal: true

require "tmpdir"
require "samagotchi/testing/rspec"

RSpec.describe "The vibe-peer plugin", :bundle do
  let(:tmpdir) { File.realpath(Dir.mktmpdir("vibe-peer")) }
  let(:state_dir) { File.join(File.dirname(sandbox.state_dir), "samagotchi", "sessions") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:bundle) { shipped_bundle("vibe-peer", host: { session_id: session.id, cwd: tmpdir, state_dir: state_dir }) }
  let(:address) { "019a1b2c-3d4e-7f80-9abc-def012345678" }

  after { FileUtils.rm_rf(tmpdir) }

  it "keeps sends inline in the outbox and says they wait" do
    bundle.pair_peer("vibe", address: address)
    text = "a" * 5000
    result = bundle.tool("vibe_send", kind: "validate", title: "check", text: text)

    expect(bundle.tools["vibe_send"].label).to eq("for Vibe")
    expect(result).to include("waiting for Vibe", "next message", "running turn ends")
    expect(result).not_to include("sent")
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to include(address, "waiting", "check")
  end

  it "refuses an invalid Vibe session id and does not offer a start action" do
    bundle.pair_peer("vibe", address: "/tmp/example")
    expect(bundle.tool("vibe_send", kind: "question", title: "q", text: "why?")).to include("isn't a Vibe session id")
    bundle.command("/vibe")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).not_to include("/vibe start")
  end
end
