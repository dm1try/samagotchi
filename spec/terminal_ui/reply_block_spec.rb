# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/testing/rspec"
require "samagotchi/terminal_ui/formatting"

# A private command's reply in a terminal (TerminalUI::ReplyBlock): as a
# card is printed, each action as the line to type, the secret whole.
RSpec.describe Samagotchi::TerminalUI::ReplyBlock, :bundle do
  let(:bundle) { load_bundle(File.expand_path("../fixtures/private_echo_bundle", __dir__)) }
  let(:view) { Object.new.extend(Samagotchi::TerminalUI::Formatting) }
  let(:params_for) { ->(name) { bundle.commands.lookup(name)&.params } }
  # As the attached terminal gets it: JSON, String keys.
  let(:wire) { JSON.parse(JSON.generate(bundle.command("/preply").to_wire)) }

  before { allow(view).to receive(:color_output?).and_return(false) }

  it "prints the reply in its order: rows with their actions, the folded group, the warning, the secret, the rest" do
    text = view.reply_block(wire, name: "/preply", params_for: params_for, width: 80)
    secret = wire.dig("secret", "text")

    expect(text.lines.map(&:chomp)).to eq([
      "┌ People",
      "│ Two here",
      "│ ● ROWMARK Alex · here now · spent $1",
      "│   → /preply cap p_ab12cd DOLLARS  Cap",
      "│   → /preply cap p_ab12cd 0  Revoke",
      "│ ○ Bo · capped",
      "│ Ended (1)",
      "│   Cy · revoked",
      "│ Anyone with the link can join.",
      "│ LABELMARK Alex's link:",
      secret,
      "│ NOTEMARK shown once",
      "│ → /preply --account ACCOUNT  Invite",
      "│ → Help",
      "https://example.com/help",
      "└"
    ])
  end

  it "prints the secret's QR code on a terminal only" do
    expect(view.reply_block(wire, params_for: params_for, qr: true).lines.size)
      .to be > view.reply_block(wire, params_for: params_for).lines.size + 5
  end

  it "prints a secret no QR code holds whole, without its code, on a terminal too" do
    long = "https://h/j/#{"a" * 3000}"
    text = view.reply_block({ "secret" => { "text" => long, "qr" => true } }, params_for: params_for, qr: true)
    expect(text.lines.map(&:chomp)).to include(long)
    expect(text).not_to include("▀")
  end

  it "prints the secret alone when the reply can't be drawn: the one-time value is never lost" do
    allow(view).to receive(:reply_block).and_raise(NoMethodError, "boom")
    expect(view.reply_block_or_secret(wire, params_for: params_for))
      .to eq("could not draw the reply; its value, shown once:\n#{wire.dig("secret", "text")}")
    expect(view.reply_block_or_secret({ "rows" => [] })).to eq("could not draw the reply")
  end

  it "prints no control character of a bundle's text: an escape sequence never reaches the terminal" do
    raw = { "title" => "T\e[2J", "body" => "line one\e]0;x\a\nline two", "warn" => "w\e[31m",
            "actions" => [{ "label" => "Go\e[5m", "command" => "/pubecho \e[2Jhi" }] }
    text = view.reply_block(raw, params_for: params_for, width: 80)
    expect(text).not_to match(/[\e\a]/)
    expect(text).to include("line one", "line two", "→ /pubecho  [2Jhi")
  end

  it "gives a line that chi parses back to the action's values, the asked field typed in" do
    cap = wire["actions"].first
    line = view.reply_action_command(cap, params_for)
    expect(line).to eq("/preply cap p_ab12cd DOLLARS")
    typed = line.sub("DOLLARS", "5").delete_prefix("/preply ")
    expect(bundle.commands.lookup("/preply").params.values(text: typed)).to eq("action" => "cap", "who" => "p_ab12cd", "dollars" => 5)

    # A value out of the declared order is an option; a word with a space stays one.
    odd = { "command" => "/preply", "values" => { "who" => "Alex Smith" }, "ask" => [{ "name" => "account" }] }
    line = view.reply_action_command(odd, params_for)
    expect(line).to eq("/preply --who Alex\\ Smith --account ACCOUNT")
    expect(bundle.commands.lookup("/preply").params.parse(line.delete_prefix("/preply ")))
      .to eq("who" => "Alex Smith", "account" => "ACCOUNT")
  end
end
