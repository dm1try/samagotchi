# frozen_string_literal: true

require "spec_helper"
require "samagotchi/panels"
require "samagotchi/web/roles"
require "samagotchi/memory_bundle/installer"
require "samagotchi/memory_bundle/builder"
require "samagotchi/memory_bundle/installed_copy"
require "tmpdir"
require "yaml"
require "digest"

# A manifest's panels: (Panels.parse_list) and who sees which
# (Panels.visible): one rule per example.
RSpec.describe Samagotchi::Panels do
  def parse(raw, bundle: "participants") = described_class.parse_list(raw, bundle: bundle)

  # The matcher for a parse that raises Invalid with +message+.
  def invalid(message) = raise_error(described_class::Invalid, message)

  let(:share) do
    { "name" => "share", "slot" => "session_bar", "label" => "participants", "title" => "Participants",
      "blocks" => ["participants"] }
  end
  let(:view) do
    { "name" => "share", "slot" => "session_bar", "label" => "participants", "title" => "Participants",
      "view" => "/participants" }
  end
  let(:rules) do
    { "name" => "rules", "slot" => "participant_bar", "visible_to" => "participants.view",
      "blocks" => [{ "text" => "chi acts under the owner's rules" }] }
  end

  describe ".parse_list" do
    it "reads the brief's two panels, and nothing for none" do
      panels = parse([share, rules])
      expect(panels.map(&:to_h)).to eq([share, rules])
      expect(panels.first.blocks.first).to be_participants
      expect(panels.last.blocks.first).to have_attributes(kind: :text, text: "chi acts under the owner's rules")
      expect(parse(nil)).to eq([])
    end

    it "takes a text-only session_bar panel with a label, markdown blocks and no title" do
      panel = parse([{ "name" => "notes", "slot" => "session_bar", "label" => "notes",
                       "blocks" => [{ "text" => "**a**" }, { "text" => "b\n\nc" }] }]).first
      expect(panel).to have_attributes(title: nil, visible_to: nil, label: "notes")
      expect(panel.blocks.map(&:text)).to eq(["**a**", "b\n\nc"])
    end

    it "refuses a list that isn't one, or of more than 3" do
      expect { parse("share") }.to invalid(/must be a list/)
      expect { parse([share, rules, share.merge("name" => "b"), share.merge("name" => "c")]) }.to invalid("panels: lists 4 panels, at most 3")
      expect { parse(["share"]) }.to invalid(/each item must be a mapping/)
    end

    it "refuses a bad name, a name twice and a key it doesn't know" do
      expect { parse([share.merge("name" => "Share")]) }.to invalid(/name "Share" isn't a panel name/)
      expect { parse([share.merge("name" => "x" * 41)]) }.to invalid(/isn't a panel name/)
      expect { parse([share, share]) }.to invalid("panels: share listed more than once")
      expect { parse([share.merge("form" => {})]) }.to invalid(/share: unknown key form/)
    end

    it "refuses a slot it doesn't know" do
      expect { parse([share.merge("slot" => "composer")]) }.to invalid(/share: slot must be session_bar or participant_bar, not "composer"/)
      expect { parse([share.except("slot")]) }.to invalid(/slot must be/)
    end

    it "keeps label to 40 and title to 200, one line each" do
      expect(parse([share.merge("label" => "x" * 40, "title" => "y" * 200)]).first.label).to eq("x" * 40)
      expect { parse([share.merge("label" => "x" * 41)]) }.to invalid(/share: label must be one line of at most 40/)
      expect { parse([share.merge("title" => "y" * 201)]) }.to invalid(/share: title must be one line of at most 200/)
      expect { parse([share.merge("title" => "two\nlines")]) }.to invalid(/share: title must be one line/)
      expect { parse([share.merge("label" => 3)]) }.to invalid(/share: label must be one line/)
    end

    it "takes 1 to 6 blocks, each participants or {text:} of at most 4000" do
      six = Array.new(6) { { "text" => "t" } }
      expect(parse([share.merge("blocks" => six)]).first.blocks.size).to eq(6)
      expect { parse([share.merge("blocks" => six + [{ "text" => "t" }])]) }.to invalid(/blocks must be a list of 1 to 6/)
      expect { parse([share.merge("blocks" => [])]) }.to invalid(/blocks must be a list of 1 to 6/)
      expect { parse([share.merge("blocks" => [{ "text" => "x" * 4001 }])]) }.to invalid(/a block is participants or \{text:/)
      expect { parse([share.merge("blocks" => [{ "form" => "x" }])]) }.to invalid(/a block is participants or \{text:/)
      expect { parse([share.merge("blocks" => ["list"])]) }.to invalid(/a block is participants or \{text:/)
    end

    it "takes the participants block once, on the session bar only" do
      expect { parse([share.merge("blocks" => %w[participants participants])]) }.to invalid(/participants block comes at most once/)
      expect { parse([rules.merge("blocks" => ["participants"])]) }.to invalid(/participants block is a session_bar block/)
    end

    it "needs a label on a session_bar panel no who-block lends words to" do
      expect { parse([share.except("label").merge("blocks" => [{ "text" => "x" }])]) }.to invalid(/needs a label/)
      expect(parse([share.except("label")]).first.label).to be_nil
    end

    it "makes a participant's bar one plain line of at most 80, seen through visible_to" do
      expect { parse([rules.except("visible_to")]) }.to invalid(/a participant_bar panel needs visible_to/)
      expect { parse([rules.merge("blocks" => [{ "text" => "x" * 81 }])]) }.to invalid(/one text block of one line, at most 80/)
      expect { parse([rules.merge("blocks" => [{ "text" => "a\nb" }])]) }.to invalid(/one text block of one line/)
      expect { parse([rules.merge("blocks" => [{ "text" => "a" }, { "text" => "b" }])]) }.to invalid(/one text block/)
    end

    it "takes visible_to only as this bundle's own <bundle>.<action>" do
      expect { parse([share.merge("visible_to" => "knowledge.view")]) }.to invalid(/share: visible_to must be participants.<action>/)
      expect { parse([share.merge("visible_to" => "participants.View")]) }.to invalid(/visible_to must be participants.<action>/)
      expect { parse([share.merge("visible_to" => "participants_admin")]) }.to invalid(/visible_to must be/)
      expect { parse([share.merge("visible_to" => "my_bundle.view")], bundle: "My_Bundle") }.to invalid(/the bundle My_Bundle can name no privilege/)
    end

    it "reads a view: panel: a command's name, no blocks, written back as it was" do
      panel = parse([view]).first
      expect(panel).to have_attributes(view: "/participants", blocks: [], label: "participants", visible_to: nil)
      expect(panel.to_h).to eq(view)
      expect(panel).not_to be_old_block
      expect(parse([share]).first).to be_old_block
    end

    it "takes blocks or view, not both, and a view only as the owner's session_bar panel with a label" do
      expect { parse([view.merge("blocks" => [{ "text" => "x" }])]) }.to invalid("panels: share: blocks or view, not both")
      expect { parse([view.merge("view" => "participants")]) }.to invalid(%r{view must be a command's name \(/name\)})
      expect { parse([view.merge("view" => "/Big")]) }.to invalid(/view must be a command's name/)
      expect { parse([view.merge("slot" => "participant_bar", "visible_to" => "participants.view")]) }
        .to invalid(/a view panel is a session_bar panel/)
      expect { parse([view.except("label")]) }.to invalid(/a view panel needs a label/)
      expect { parse([view.merge("visible_to" => "participants.view")]) }.to invalid(/a view panel is the owner's: no visible_to/)
      expect { parse([view.except("view")]) }.to invalid(/blocks must be a list of 1 to 6 blocks \(or the panel a view: command\)/)
    end
  end

  describe ".visible" do
    def seen(role, panels = parse([share, rules, { "name" => "notes", "slot" => "session_bar", "label" => "n",
                                                   "visible_to" => "participants.view", "blocks" => ["participants", { "text" => "t" }] }]))
      described_class.visible(panels, holds: ->(name) { Samagotchi::Web::Roles.holds?(role, name) })
    end

    it "shows the owner every panel, the who-block included" do
      expect(seen(:owner).map(&:name)).to eq(%w[share rules notes])
      expect(seen(:owner).last.blocks.size).to eq(2)
    end

    it "shows a participant nothing when no role lists the privilege" do
      stub_const("Samagotchi::Web::Roles::BUNDLE", {}.freeze)
      expect(seen(:participant)).to eq([])
    end

    it "shows a holder (a participant: Roles::BUNDLE) only visible_to's panels, whole (the old block is drawn nowhere)" do
      expect(seen(:participant).map(&:name)).to eq(%w[rules notes])
      expect(seen(:participant).last.blocks.map(&:kind)).to eq(%i[participants text])
    end

    it "gives a principal with no role none, and the owner a view panel" do
      expect(seen(:nobody)).to eq([])
      expect(seen(:owner, parse([view])).map(&:view)).to eq(["/participants"])
      expect(seen(:participant, parse([view]))).to eq([])
    end

    it "never raises for a panel without visible_to, whatever the bundle's name" do
      panel = parse([share], bundle: "My_Bundle")
      expect(seen(:participant, panel)).to eq([])
      expect(seen(:owner, panel).size).to eq(1)
    end
  end

  # The kept manifest's panels: go with the bundle wherever chi writes its
  # manifest.yml again: a bundle build and the installed copy chi update checks.
  describe "an installed bundle's panels" do
    let(:tmpdir) { Dir.mktmpdir("panels") }

    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }
    after { FileUtils.rm_rf(tmpdir) }

    it "survive a bundle build and the installed copy" do
      src = File.join(tmpdir, "src")
      FileUtils.mkdir_p(src)
      File.write(File.join(src, "identity.md"), "# Id\n")
      File.write(File.join(src, "manifest.yml"), YAML.dump(
        "name" => "participants", "version" => "1.0.0", "scope" => "system",
        "files" => { "identity.md" => "sha256:#{Digest::SHA256.hexdigest("# Id\n")}" }, "panels" => [share, rules]
      ))
      # Not chi's copy of participants (a shipped name): forced, as --force would.
      Samagotchi::MemoryBundle::Installer.new(source: src, name: "participants", scope: "system", strict: true, force: true).run

      out = File.join(tmpdir, "out")
      Samagotchi::MemoryBundle::Builder.new(scope: "system", name: "participants", out: out).run
      expect(Samagotchi::BundleManifest.read(dir: out).panels.map(&:to_h)).to eq([share, rules])
      record = Samagotchi::MemoryBundle::Provenance.new(name: "participants").record
      Samagotchi::MemoryBundle::InstalledCopy.with(record) do |dir|
        expect(Samagotchi::BundleManifest.read(dir: dir).panels.map(&:to_h)).to eq([share, rules])
      end
    end
  end
end
