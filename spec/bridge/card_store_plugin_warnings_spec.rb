# frozen_string_literal: true

require "samagotchi/bridge/card_store"

# The kept "plugins" load warnings after a /reload (hot reload A2, step 7):
# the worker's command_ran with changed plugin_warnings carries the line
# that stands now, and the store keeps it in place of its own, so a UI that
# joins later draws no line of a version that is gone.
RSpec.describe Samagotchi::Bridge::CardStore, "after a reload" do
  let(:store) { described_class.new }

  def warning(message, label: "plugins") = { type: :guardrail_warning, message: message, label: label }

  def reloaded(message, changed: ["plugin_warnings"])
    { type: :command_ran, line: "/reload spikey", status: "ok", changed: changed, plugin_warning: message }
  end

  def kept = store.list.select { |entry| entry[:type] == :guardrail_warning }.map { |entry| [entry[:label], entry[:message]] }

  before do
    store.call({ type: :turn_started, turn_id: "t1" })
    store.call(warning("plugin plugin.rb (bundle spikey) failed to load (boom); plugin plugin.rb (bundle other) failed to load (x)"))
    store.call(warning("rule r failed", label: nil))
    store.call({ type: :turn_completed, turn_id: "t1" })
    store.call(warning("plugin.rb (bundle spikey) after_turn hook failed (y): it's skipped"))
  end

  it "replaces the kept plugins lines with the one that stands now, in the first one's place" do
    store.call(reloaded("plugin plugin.rb (bundle other) failed to load (x)"))

    expect(kept).to eq([["plugins", "plugin plugin.rb (bundle other) failed to load (x)"], [nil, "rule r failed"]])
    expect(store.list.find { |entry| entry[:label] == "plugins" }[:turns_since]).to be_nil
  end

  it "drops them all when nothing stands, and keeps every other warning" do
    store.call(reloaded(nil))

    expect(kept).to eq([[nil, "rule r failed"]])
  end

  it "leaves them alone for any other command_ran" do
    store.call(reloaded(nil, changed: ["commands"]))
    store.call({ type: :command_ran, line: "/title x", status: "ok", changed: ["title"] })

    expect(kept.map(&:first)).to eq(["plugins", nil, "plugins"])
  end
end
