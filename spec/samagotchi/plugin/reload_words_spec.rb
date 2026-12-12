# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/reload_words"

RSpec.describe Samagotchi::Plugin::ReloadWords do
  describe ".way" do
    it "writes each form as a person's /reload line or as the agent's call" do
      forms = { installed: ["/reload probe", 'plugin_reload(bundle: "probe")'],
                from: ["/reload probe --from PATH", 'plugin_reload(bundle: "probe", from: "PATH")'],
                back: ["/reload probe --back", 'plugin_reload(bundle: "probe", back: true)'],
                to: ["/reload probe --to HASH", 'plugin_reload(bundle: "probe", to: "HASH")'],
                out: ["/reload probe --out", 'plugin_reload(bundle: "probe", out: true)'],
                list: ["/reload probe --list", "chi self plugins probe"] }
      forms.each do |form, (person, agent)|
        expect([described_class.way("probe", form, agent: false), described_class.way("probe", form, agent: true)])
          .to eq([person, agent]), form.inspect
      end
    end

    it "puts a given path or hash in place of the word" do
      expect(described_class.way("probe", :to, agent: true, hash: "77aa01bc")).to eq('plugin_reload(bundle: "probe", to: "77aa01bc")')
      expect(described_class.way("probe", :from, agent: false, path: "/w")).to eq("/reload probe --from /w")
    end
  end

  it "ends a switch's and an out's note with the agent's road, and still finds the note's bundle" do
    [described_class::SWITCH_NOTE, described_class::OUT_NOTE].each do |ending|
      expect(ending).to end_with(described_class::AGENT_ROAD)
      expect(described_class.switch_note_bundle("probe@1a2b3c4d is in\n#{ending}")).to eq("probe")
    end
  end
end
