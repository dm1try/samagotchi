# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/plugin/context"

# ctx.chips through the Engine's real plugin_host: chips.json in the
# session's own folder, and one :chips_updated per change (none for the same
# chip again), announced into the event log.
RSpec.describe Samagotchi::Engine, "ctx.chips" do
  let(:state_dir) { Dir.mktmpdir("engine-chips-") }
  let(:engine) { described_class.new.tap { |e| e.session_state_dir = state_dir } }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd) }
  let(:ctx) { Samagotchi::Plugin::Context.new(bundle: "cost-cap", label: "l", settings: {}, host: engine.send(:plugin_host)) }
  let(:announced) { [] }

  before do
    engine.session = session
    engine.subscribe(observer: ->(event) { announced << event if event[:type] == :chips_updated })
  end

  after { FileUtils.rm_rf(state_dir) }

  it "writes the session's chips.json and announces each change once" do
    ctx.chips.set("cap", label: "cap · $1.00 of $5.00")
    ctx.chips.set("cap", label: "cap · $1.00 of $5.00")
    ctx.chips.set("cap", label: "cap · $2.00 of $5.00", state: :warn)
    ctx.chips.remove("cap")
    ctx.chips.remove("cap")

    expect(announced.size).to eq(3)
    expect(announced.first).to include(type: :chips_updated, session_id: session.id)
    expect(announced.first[:at]).to be_a(String)
    expect(File.exist?(Samagotchi::SessionChips.path(session.id, state_dir: state_dir))).to be false
  end

  it "keeps the chip in the session's folder, where chi web reads it" do
    ctx.chips.set("cap", label: "cap · $1.00 of $5.00")
    expect(Samagotchi::SessionChips.read(session.id, state_dir: state_dir)).to include("cost-cap" => include("cap"))
  end

  it "does nothing with no session" do
    bare = described_class.new.tap { |e| e.session_state_dir = state_dir }
    plain = Samagotchi::Plugin::Context.new(bundle: "b", label: "l", settings: {}, host: bare.send(:plugin_host))
    expect(plain.chips.set("x", label: "x")).to be false
  end
end
