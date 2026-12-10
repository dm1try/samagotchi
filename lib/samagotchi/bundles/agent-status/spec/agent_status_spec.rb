# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The agent-status plugin through the bundle test kit: status_set writes
# the "status" chip (bundle.chips, in memory), /agent-status prints or
# clears it.
RSpec.describe "The agent-status bundle", :bundle do
  let(:bundle) { shipped_bundle("agent-status") }

  def chip = bundle.chips["status"]

  describe "status_set" do
    it "is declared only by a kit that adds it, and kept for the owner" do
      entry = bundle.tools["status_set"]
      expect(entry.declare).to eq(:kit)
      expect(entry.label).to eq("setting status")
      expect(entry.preview.call({ "label" => "specs: 3 of 5 green" })).to eq("specs: 3 of 5 green")
      expect(entry.preview.call({ "label" => "two\nlines  #{"x" * 50}" })).to eq("two lines #{"x" * 30}")
      tool = bundle.declarations.find { |call| call.name == :tool }
      expect(tool.options[:privilege]).to eq("agent-status.set")
      expect(tool.args.last).not_to include("\n")
    end

    it "sets the chip: label, look, dot, age, body and a Clear button" do
      result = bundle.tool("status_set", label: "specs: 3 of 5 green", body: "Next: the **web** spec.")
      expect(result).to eq("status: specs: 3 of 5 green (working)")
      expect(chip).to include("label" => "specs: 3 of 5 green", "state" => "ok", "dot" => true,
                              "title" => "the agent's status", "body" => "Next: the **web** spec.")
      expect(Time.iso8601(chip["at"])).to be_within(5).of(Time.now)
      expect(chip["actions"].map { |action| action.slice("label", "command") })
        .to eq([{ "label" => "Clear", "command" => "/agent-status clear" }])
    end

    it "replaces the chip on the next set" do
      bundle.tool("status_set", label: "reading the code")
      bundle.tool("status_set", label: "specs: 5 of 5 green", state: "done")
      expect(bundle.chips.keys).to eq(["status"])
      expect(chip).to include("label" => "specs: 5 of 5 green", "state" => "ok", "dot" => false, "body" => "")
    end

    it "maps each state to core's looks" do
      looks = %w[working waiting blocked done].map do |state|
        bundle.tool("status_set", label: "x", state: state)
        [chip["state"], chip["dot"]]
      end
      expect(looks).to eq([["ok", true], ["warn", true], ["error", true], ["ok", false]])
    end

    it "takes a state in any case" do
      expect(bundle.tool("status_set", label: "x", state: "WAITING")).to eq("status: x (waiting)")
      expect(chip).to include("state" => "warn", "dot" => true)
    end

    it "cuts a long body at 600 characters and a long label at 40" do
      result = bundle.tool("status_set", label: "a" * 50, body: "b" * 700)
      expect(chip["body"]).to eq("#{"b" * 599}…")
      expect(chip["label"].length).to eq(40)
      expect(result).to eq("status: #{chip["label"]} (working)")
    end

    it "refuses a state outside the list, and an empty label, setting nothing" do
      expect(bundle.tool("status_set", label: "x", state: "sleeping"))
        .to eq('Error: state must be one of working, waiting, blocked, done, not "sleeping"')
      expect(bundle.tool("status_set", label: "  ")).to start_with("Error: label is required")
      expect(bundle.tool("status_set", label: "\x01\x02")).to start_with("Error: label is required")
      expect(bundle.chips).to be_empty
      expect(bundle.chip_writes).to eq(0)
    end
  end

  describe "/agent-status" do
    it "says there is none before a set" do
      expect(bundle.command("/agent-status")).to eq("agent-status: no status set")
      expect(bundle.command("/agent-status clear")).to eq("agent-status: no status set")
    end

    it "prints the line, its state, age and body" do
      bundle.tool("status_set", label: "waiting on the schema", state: "waiting", body: "Two designs: A or B?")
      expect(bundle.command("/agent-status"))
        .to match(/\Aagent-status: waiting on the schema \(waiting, set \d+s ago\)\n\nTwo designs: A or B\?\z/)
    end

    it "clears the chip" do
      bundle.tool("status_set", label: "done", state: "done")
      expect(bundle.command("/agent-status clear")).to eq("agent-status: cleared")
      expect(bundle.chips).to be_empty
      expect(bundle.command("/agent-status")).to eq("agent-status: no status set")
    end

    it "runs beside a turn (anytime) and names its usage" do
      expect(bundle.commands.lookup("/agent-status").anytime).to be(true)
      expect(bundle.command("/agent-status everything")).to eq("usage: /agent-status [clear]")
    end
  end
end
