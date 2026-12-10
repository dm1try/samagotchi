# frozen_string_literal: true

require "spec_helper"
require "samagotchi/steer_cut_note"

# The words a /cut's answer shows, in both TUIs and chi send --cut.
RSpec.describe Samagotchi::SteerCutNote do
  it "words each outcome" do
    expect(described_class.for(:now)).to eq("(cut in now)")
    expect(described_class.for(:waits, 12)).to eq("(cuts in once the thinking passes 12 s)")
    expect(described_class.for(:off)).to eq("(cutting is off; goes in at the next step)")
  end

  it "waits the global steer.cut_after when the run didn't say" do
    allow(Samagotchi::SteerCut).to receive(:cut_after).and_return(7)
    expect(described_class.for(:waits)).to eq("(cuts in once the thinking passes 7 s)")
  end

  it "takes an outcome it doesn't know as off" do
    expect(described_class.for(:unknown)).to eq(described_class::OFF)
  end
end
