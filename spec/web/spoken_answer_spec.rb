# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/spoken_answer"

# The words a small surface gets in a wait's text.
RSpec.describe Samagotchi::Web::SpokenAnswer do
  let(:voice) { Samagotchi::ReplyFor.parse("voice") }

  def question(text, options: nil, **fields) = Samagotchi::PendingQuestion.new(id: "q1", question: text, options: options, **fields)

  describe ".question" do
    it "is the question, then its choices; no choices without options" do
      expect(described_class.question(question("Gross or net prices?", options: %w[gross net]), voice))
        .to eq("Gross or net prices? Choices: gross, net.")
      expect(described_class.question(question("Which list?"), voice)).to eq("Which list?")
      expect(described_class.question(question("Which list?", options: []), voice)).to eq("Which list?")
    end

    it "ends a question that has no end before the choices, and makes both plain for a plain surface only" do
      asked = question(" Pick a **price** ", options: ["`gross`", "net"])
      expect(described_class.question(asked, voice)).to eq("Pick a price. Choices: gross, net.")
      expect(described_class.question(asked, Samagotchi::ReplyFor.parse({ "room" => "short" }))).to eq("Pick a **price**. Choices: `gross`, net.")
    end

    it "is nil for a question only a full screen answers, and for none" do
      [question("Run it?", kind: "approval"), question("Spend?", kind: "hook"), question("Do it?", user_only: true), nil].each do |asked|
        expect(described_class.question(asked, voice)).to be_nil
      end
      expect(described_class.question(question("Go on?", kind: "continue", options: %w[Continue Stop]), voice)).to eq("Go on? Choices: Continue, Stop.")
    end
  end
end
