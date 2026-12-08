# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_chips"
require "samagotchi/plugin/context"
require_relative "../../support/old_participants_manifest"

# ctx.panels (Plugin::PanelWords): a view: panel's chip words and the poke
# that makes an open panel ask again, over a store of SessionChips' kind
# (panels.json). Each rule once; then through the Engine's real host.
RSpec.describe Samagotchi::Plugin::PanelWords do
  let(:store) { Samagotchi::SessionChips::Memory.new }
  let(:words) { described_class.new("participants", -> { store }) }
  let(:mine) { -> { store.all["participants"] || {} } }

  it "says a panel's label, tooltip, dot and state; the same words twice write nothing" do
    expect(words.set("share", label: "2 participants", title: "Participants: Alex, Bo", dot: true)).to be true
    expect(words.set("share", label: "2 participants", title: "Participants: Alex, Bo", dot: :on)).to be false
    expect(store.writes).to eq(1)
    expect(mine.call["share"]).to include("label" => "2 participants", "title" => "Participants: Alex, Bo", "dot" => "on",
                                          "state" => "ok")
    expect(mine.call["share"]).not_to have_key("dot_until")
  end

  it "takes a dot as on, off, none, or a time it is on until" do
    words.set("share", label: "x", dot: :off)
    expect(mine.call["share"]["dot"]).to eq("off")
    words.set("share", label: "x", dot: nil)
    expect(mine.call["share"]).not_to have_key("dot")
    words.set("share", label: "x", dot: false)
    expect(mine.call["share"]).not_to have_key("dot")
    words.set("share", label: "x", dot: Time.utc(2026, 12, 8, 10, 2, 0))
    expect(mine.call["share"]).to include("dot_until" => "2026-12-08T10:02:00Z")
    expect(mine.call["share"]).not_to have_key("dot")
    expect { words.set("share", label: "x", dot: "on") }.to raise_error(ArgumentError, /dot: is true, :on, :off, nil or a Time/)
  end

  it "bumps rev on refresh, keeps it through set, and never bumps on set" do
    words.set("share", label: "a")
    expect(mine.call["share"]).not_to have_key("rev")
    expect(words.refresh("share")).to be true
    expect(words.refresh("share")).to be true
    expect(mine.call["share"]["rev"]).to eq(2)
    words.set("share", label: "b")
    expect(mine.call["share"]).to include("label" => "b", "rev" => 2)
    expect(words.refresh("other")).to be true
    expect(mine.call["other"]).to eq("rev" => 1, "set_at" => mine.call["other"]["set_at"])
  end

  it "keeps a chip's limits: a label cut to 40, one line; a state of three; a name of a panel's shape" do
    words.set("share", label: "x" * 50, title: "two\nlines")
    expect(mine.call["share"]["label"].length).to eq(40)
    expect(mine.call["share"]["title"]).to eq("two lines")
    expect { words.set("share", label: " ") }.to raise_error(ArgumentError, /needs a label/)
    expect { words.set("share", label: "x", state: :bad) }.to raise_error(ArgumentError, /state is one of ok, warn, error/)
    expect { words.set("Share", label: "x") }.to raise_error(ArgumentError, /panel's name is lowercase/)
    expect { words.refresh("a b") }.to raise_error(ArgumentError, /panel's name/)
  end

  # Where the manifest is at hand (Host#panel_names), a name it doesn't declare on the session bar is refused: a
  # typo would be drawn nowhere and say nothing. Not at hand (nil): the shape alone.
  it "refuses a name that isn't one of the bundle's session_bar panels, where its manifest is at hand" do
    named = described_class.new("participants", -> { store }, names: -> { %w[share] })
    expect(named.set("share", label: "x")).to be true
    expect { named.set("shar", label: "x") }.to raise_error(ArgumentError, /participants declares no session_bar panel "shar" \(its manifest's panels: share\)/)
    expect { named.refresh("rules") }.to raise_error(ArgumentError, /no session_bar panel "rules"/)
    expect(words.set("anything", label: "x")).to be true
  end

  it "removes a panel's words, lists only its own bundle's, and does nothing with no session" do
    described_class.new("other", -> { store }).set("x", label: "theirs")
    words.set("share", label: "mine")
    expect(words.list.keys).to eq(["share"])
    expect(words.list["share"]).to include(label: "mine")
    expect(words.remove("share")).to be true
    expect(words.remove("share")).to be false
    expect(store.all.keys).to eq(["other"])
    expect(described_class.new("b", -> {}).set("x", label: "x")).to be false
    expect(described_class.new("b", -> {}).list).to eq({})
  end

  describe "through the Engine's host" do
    let(:state_dir) { Dir.mktmpdir("panel-words-") }
    let(:engine) { Samagotchi::Engine.new.tap { |e| e.session_state_dir = state_dir } }
    let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd) }
    let(:ctx) { Samagotchi::Plugin::Context.new(bundle: "participants", label: "l", settings: {}, host: engine.send(:plugin_host)) }
    let(:announced) { [] }

    before do
      engine.session = session
      engine.subscribe(observer: ->(event) { announced << event if event[:type] == :chips_updated })
    end

    after { FileUtils.rm_rf(state_dir) }

    it "writes panels.json beside chips.json and announces :chips_updated once per change" do
      ctx.panels.set("share", label: "participants · invite")
      ctx.panels.set("share", label: "participants · invite")
      ctx.panels.refresh("share")

      expect(announced.size).to eq(2)
      expect(announced.first).to include(type: :chips_updated, session_id: session.id)
      read = Samagotchi::SessionChips.read(session.id, state_dir: state_dir, file: described_class::FILE)
      expect(read).to match("participants" => { "share" => include("label" => "participants · invite", "rev" => 1) })
      expect(Samagotchi::SessionChips.read(session.id, state_dir: state_dir)).to eq({})
    end

    it "checks a name against the installed bundle's session_bar panels; not installed, its shape only" do
      panel = ->(name, slot) { Samagotchi::Panels::Panel.new(name: name, slot: slot, label: name, title: nil, visible_to: [], blocks: [], view: nil) }
      manifest = instance_double(Samagotchi::InstalledBundles::Manifest, panels: [panel.call("share", "session_bar"), panel.call("rules", "participant_bar")])
      record = instance_double(Samagotchi::InstalledBundles::Record, manifest: manifest)
      allow(Samagotchi::InstalledBundles).to receive(:standing).with("participants")
                                                               .and_return(Samagotchi::InstalledBundles::Standing.new(name: "participants", record: record, refusal: nil))
      expect(ctx.panels.set("share", label: "x")).to be true
      expect { ctx.panels.set("rules", label: "x") }.to raise_error(ArgumentError, /no session_bar panel "rules" \(its manifest's panels: share\)/)

      allow(Samagotchi::InstalledBundles).to receive(:standing).with("participants").and_return(nil)
      other = Samagotchi::Plugin::Context.new(bundle: "participants", label: "l", settings: {}, host: engine.send(:plugin_host))
      expect(other.panels.set("anything", label: "x")).to be true
    end

    # participants 0.2.0 (0.205.0's: its panels: has the participants block
    # Panels refuses) until chi update: the worker reads its panels as none,
    # nothing raised; 0.2.0's plugin never calls ctx.panels, so its only
    # reader is this check, which then refuses every name.
    describe "an installed participants 0.2.0" do
      include OldParticipantsManifest

      around { |example| with_config_home(File.join(state_dir, "config")) { example.run } }

      it "reads its session_bar panels as none, nothing raised" do
        install_old_participants!(state_dir)
        expect(engine.send(:plugin_host).panel_names.call("participants")).to eq([])
        expect { ctx.panels.set("share", label: "x") }.to raise_error(ArgumentError, /no session_bar panel "share"/)
      end
    end
  end
end
