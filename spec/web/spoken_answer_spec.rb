# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/spoken_answer"

# The words a small surface gets in a wait's text.
RSpec.describe Samagotchi::Web::SpokenAnswer do
  let(:voice) { Samagotchi::ReplyFor.parse("voice") }

  def question(text, options: nil, **fields) = Samagotchi::PendingQuestion.new(id: "q1", question: text, options: options, **fields)

  describe ".ended" do
    def result(status, **) = Samagotchi::ReplyWait::Result.new(status: status, **)

    it "says in a sentence how a wait ended that has no text, without a command to type" do
      { result(:done) => "the turn ended with no visible answer.",
        result(:no_reply, outcome: "failed") => "the turn failed.",
        result(:no_reply, outcome: "exhausted", limit: 5) => "the turn ran out of iterations (5 steps) before it answered.",
        result(:no_reply) => "the turn ended without a reply (canceled, failed or empty).",
        result(:stopped) => "the session was stopped.",
        result(:worker_gone) => "its worker is gone.",
        result(:error) => "its worker failed." }.each do |ended, words|
        expect(described_class.ended(ended)).to eq(words)
      end
    end
  end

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

  describe ".choice" do
    def choice(words, options) = described_class.choice(Samagotchi::PendingQuestion.new(question: "Which?", options: options), words)

    it "is the option whose label the words are as a whole, in any case and with any end" do
      expect(choice("net", %w[Gross Net])).to eq("Net")
      expect(choice(" GROSS. ", %w[Gross Net])).to eq("Gross")
      expect(choice("with  tax!", ["With tax", "**Without** tax?"])).to eq("With tax")
      expect(choice("without tax", ["With tax", "**Without** tax?"])).to eq("**Without** tax?")
      expect(["net please", "the net one", "", "?"].map { |words| choice(words, %w[Gross Net]) }).to all(be_nil)
    end

    it "is the option of that number, by its digit or its word" do
      expect(["1", "2.", "Two", "one"].map { |words| choice(words, %w[gross net]) }).to eq(%w[gross net net gross])
      expect(%w[3 0 three 12].map { |words| choice(words, %w[gross net]) }).to all(be_nil)
    end

    it "is never a number's guess: labels with numbers of their own are named by their labels only" do
      expect(choice("3", %w[1 3 5])).to eq("3")
      expect(choice("2", %w[1 3 5])).to be_nil
      expect(choice("2", ["1 bag", "3 bags"])).to be_nil
      expect(choice("two", ["one bag", "three bags"])).to be_nil
    end

    it "is nothing when two labels sound the same, or there are none" do
      expect(choice("c", ["C", "C++"])).to be_nil
      expect(choice("yes", nil)).to be_nil
    end
  end
end
