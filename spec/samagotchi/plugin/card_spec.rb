# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/card"

# Plugin::Card.build: the checked card event Engine#show_card routes (its
# routing: cards_spec.rb).
RSpec.describe Samagotchi::Plugin::Card do
  def build(**overrides)
    described_class.build(source: "b", title: " T ", body: nil, actions: [], level: :info, id: nil, **overrides)
  end

  it "normalizes the card and gives it an id when none is given" do
    card = build(actions: [{ "label" => " ", "command" => "/x go" }], level: "warn")
    expect(card).to include(type: :card, source: "b", title: "T", body: "", level: :warn,
                            actions: [{ label: "/x go", command: "/x go" }])
    expect(card[:id]).to match(/\A\h{8}\z/)
    expect(build(id: " c1 ")[:id]).to eq("c1")
  end

  it "refuses a card without a title, a bad level, too many or bad actions" do
    expect { build(title: " ") }.to raise_error(ArgumentError, "a card needs a title")
    expect { build(level: :error) }.to raise_error(ArgumentError, /card level must be one of info, warn/)
    expect { build(actions: Array.new(7) { { command: "/x" } }) }.to raise_error(ArgumentError, /at most 6 actions/)
    expect { build(actions: ["/x"]) }.to raise_error(ArgumentError, /is a Hash/)
    expect { build(actions: [{ command: "/x\n/y" }]) }.to raise_error(ArgumentError, /needs a command/)
  end

  it "takes a url action: label + an http(s) address with a host" do
    card = build(actions: [{ label: " Open ", url: " https://linear.app/oauth?x=1 " }, { command: "/x" }])
    expect(card[:actions]).to eq([{ label: "Open", url: "https://linear.app/oauth?x=1" },
                                  { label: "/x", command: "/x" }])
    long = "https://a.example/#{"x" * 3000}"
    expect(build(actions: [{ label: "Go", url: long }])[:actions].first[:url]).to eq(long)
  end

  it "refuses an action with both or neither, a bad url, or a url without a label" do
    expect { build(actions: [{ label: "x", command: "/x", url: "https://a.example" }]) }
      .to raise_error(ArgumentError, /not both/)
    expect { build(actions: [{ label: "x" }]) }.to raise_error(ArgumentError, /needs a command/)
    ["javascript:alert(1)", "file:///etc/passwd", "https://", "https://linear.app@evil.example/",
     "https://a.example/#{"x" * 4100}", "ftp://a.example"].each do |url|
      expect { build(actions: [{ label: "x", url: url }]) }.to raise_error(ArgumentError, /url must be http/), url
    end
    expect { build(actions: [{ url: "https://a.example" }]) }.to raise_error(ArgumentError, /needs a label/)
  end

  it "takes a row's control characters out (a forged cwd's escape sequence never reaches a terminal)" do
    card = build(rows: [{ title: "\e]0;owned\a~/p\e[2J", sub: "a\u0085b\u007fc" }])

    expect(card[:rows]).to eq([{ title: "]0;owned ~/p [2J", sub: "a b c" }])
  end

  it "takes rows: each a title and a sub line, its actions the ones that name it (row:)" do
    card = build(rows: [{ title: " coordinator ", sub: "~/p/s · started 3 h ago" }, { "title" => "plan" }],
                 actions: [{ label: "Show", command: "/claude show 1a2b3c4d", row: 0 },
                           { label: "Pair", command: "/claude pair 1a2b3c4d", row: 0, primary: true },
                           { label: "Pair", command: "/claude pair 5e6f7a8b", row: 1 },
                           { label: "Cancel", command: "/claude unpair" }])
    expect(card[:rows]).to eq([{ title: "coordinator", sub: "~/p/s · started 3 h ago" }, { title: "plan", sub: "" }])
    expect(card[:actions]).to eq([{ label: "Show", command: "/claude show 1a2b3c4d", row: 0 },
                                  { label: "Pair", command: "/claude pair 1a2b3c4d", row: 0, primary: true },
                                  { label: "Pair", command: "/claude pair 5e6f7a8b", row: 1 },
                                  { label: "Cancel", command: "/claude unpair" }])
    expect(build).not_to have_key(:rows)
  end

  it "counts a row's actions apart from the card's own 6, and refuses a bad row or one that isn't there" do
    rows = Array.new(8) { |i| { title: "r#{i}" } }
    actions = rows.each_index.flat_map { |i| [{ command: "/s #{i}", row: i }, { command: "/p #{i}", row: i }] }
    expect(build(rows: rows, actions: actions + Array.new(6) { { command: "/x" } })[:actions].size).to eq(22)
    expect { build(rows: rows + [{ title: "r8" }]) }.to raise_error(ArgumentError, /at most 8 rows/)
    expect { build(rows: [{ title: " " }]) }.to raise_error(ArgumentError, /a row needs a title or a sub line/)
    expect(build(rows: [{ sub: "waiting 10 min" }])[:rows]).to eq([{ title: "", sub: "waiting 10 min" }])
    expect { build(rows: ["x"]) }.to raise_error(ArgumentError, /a card row is a Hash/)
    expect { build(rows: [{ title: "a" }], actions: [{ command: "/x", row: 1 }]) }.to raise_error(ArgumentError, /row 1 isn't one/)
    expect { build(actions: [{ command: "/x", row: 0 }]) }.to raise_error(ArgumentError, /row 0 isn't one/)
    expect { build(rows: [{ title: "a" }], actions: Array.new(4) { { command: "/x", row: 0 } }) }
      .to raise_error(ArgumentError, /at most 3 actions in a row/)
  end
end
