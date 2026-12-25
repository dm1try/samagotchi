# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/testing/rspec"
require "samagotchi/plugin/reply"
require "samagotchi/commands/registry"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "support/test_backend"

# ctx.reply (docs/plugins.md, Commands): the checked value, its wire as
# reply_drawer.js reads it, and the rules for an action's values: and ask:.
RSpec.describe Samagotchi::Plugin::Reply do
  let(:commands) do
    Samagotchi::Commands::Registry.new.tap do |registry|
      registry.register("/x", "private", private_command: true, source: "b",
                                         params: Samagotchi::Commands::Params.build(
                                           "/x", action: { enum: %w[list cap], default: "list" }, who: {},
                                                 dollars: { type: "number", label: "Cap $" },
                                                 expires: { choices: { "1d" => "1 day", "7d" => "7 days" }, label: "Expires" },
                                                 account: { placeholder: "Their account", input: "email", max: 80,
                                                            description: "Where the invite goes" }
                                         )) { |_values| nil }
      registry.register("/pub", "public", source: "b",
                                          params: Samagotchi::Commands::Params.build("/pub", who: {})) { |_values| nil }
      registry.register("/plain", "private, no params", private_command: true, source: "b") { |_args| nil }
    end
  end

  def build(**reply) = described_class.build(commands: commands, **reply)

  # What reply_drawer.js reads (its header).
  row_keys = %i[title note sub dot state group].freeze
  action_keys = %i[label row primary confirm open command private values ask url].freeze
  field_keys = %i[name type label placeholder help description required max choices input value].freeze

  it "puts every key of the drawer's wire shape on each part, nil where not given" do
    wire = build(title: "T", rows: [{ title: "Alex" }], actions: [{ label: "Go", command: "/plain" },
                                                                  { label: "Cap", row: 0, command: "/x", ask: ["dollars"] }],
                 secret: { text: "s3cr3t" }).to_wire

    expect(wire.keys).to eq(%i[title body warn rows secret actions])
    expect(wire[:rows].first.keys).to eq(row_keys)
    expect(wire[:actions].map(&:keys)).to all(eq(action_keys))
    expect(wire[:actions].last[:ask].first.keys).to eq(field_keys)
    expect(wire[:secret]).to eq(text: "s3cr3t", label: nil, note: nil, qr: false)
    expect(wire[:actions].first).to include(private: true, values: {}, ask: [], row: nil, primary: false, open: false)
    expect(JSON.parse(JSON.generate(wire))["actions"].last["ask"].first).to include("value" => nil, "choices" => nil)
  end

  it "says a row's dot and state as words: true or :on is on, :off is off, none is nil" do
    rows = build(rows: [{ title: "a", dot: true, state: :ok }, { title: "b", dot: :on, state: "warn" },
                        { title: "c", dot: :off, state: :error }, { sub: "d", group: "Ended" }]).rows
    expect(rows.map { |row| [row[:dot], row[:state]] }).to eq([%w[on ok], %w[on warn], %w[off error], [nil, nil]])
    expect(rows.last).to include(title: "", sub: "d", group: "Ended")
    expect { build(rows: [{ title: "a", dot: :maybe }]) }.to raise_error(ArgumentError, /dot is true, false, :on or :off/)
    # false is no mark, as left out: `dot: here?` works.
    expect(build(rows: [{ title: "a", dot: false }]).rows.first[:dot]).to be_nil
    expect { build(rows: [{ title: "a", state: :bad }]) }.to raise_error(ArgumentError, /state is one of ok, warn, error/)
  end

  it "resolves ask: against the command's params: into full fields, a given value as the field's start" do
    action = build(actions: [{ label: "Cap", command: "/x", values: { action: "cap", who: "p_1", dollars: "2.5", expires: "7d" },
                               ask: %w[dollars expires account] }]).actions.first

    expect(action).to include(command: "/x", private: true, values: { "action" => "cap", "who" => "p_1" })
    expect(action[:ask]).to eq([
      { name: "dollars", type: "number", label: "Cap $", placeholder: nil, help: nil, description: nil, required: false,
        max: nil, choices: nil, input: nil, value: 2.5 },
      { name: "expires", type: "string", label: "Expires", placeholder: nil, help: nil, description: nil, required: false,
        max: nil, choices: [["1d", "1 day"], ["7d", "7 days"]], input: nil, value: "7d" },
      { name: "account", type: "string", label: nil, placeholder: "Their account", help: nil,
        description: "Where the invite goes", required: false, max: 80, choices: nil, input: "email", value: nil }
    ])
    # nil or a blank text is not given: the field starts empty (a row with no cap yet).
    none = build(actions: [{ command: "/x", values: { who: "p_1", dollars: nil, account: " " }, ask: %w[dollars] }]).actions.first
    expect(none).to include(values: { "who" => "p_1" })
    expect(none[:ask].first).to include(name: "dollars", value: nil)
    # An enum with no choices: offers its values; its default starts it.
    expect(build(actions: [{ command: "/x", ask: ["action"] }]).actions.first[:ask].first)
      .to include(choices: [%w[list list], %w[cap cap]], value: "list")
  end

  it "refuses an unknown command or param, ask: or values: on a public command, and a bad value" do
    {
      { command: "/nope", ask: ["who"] } => "a reply action's command /nope isn't one of this session's",
      { command: "/x more", values: {} } => "a reply action with values: or ask: names its command alone (/x)",
      # The name only, never the line's words (a public command's error is announced).
      { command: "/nope WORDMARK", ask: ["who"] } => "a reply action's command /nope isn't one of this session's",
      { command: "/x", ask: ["nick"] } => "a reply action names /x's param nick, which it doesn't have",
      { command: "/x", values: { nick: 1 } } => "a reply action names /x's param nick, which it doesn't have",
      { command: "/pub", ask: ["who"] } => "a reply action's values: and ask: are for a private command with params: (/pub isn't)",
      { command: "/plain", values: {} } => "a reply action's values: and ask: are for a private command with params: (/plain isn't)",
      { command: "/x", values: { dollars: "two" } } => "a reply action's /x dollars: a number, like 2 or 2.50",
      { command: "/x", ask: %w[who who] } => "a reply action asks for a param twice",
      { command: "/x", values: { who: "a\nb" } } => "a reply action's /x who: one line, with no control characters"
    }.each do |action, message|
      expect { build(actions: [action]) }.to raise_error(ArgumentError, message)
    end
    expect { described_class.build(actions: [{ command: "/x", ask: ["who"] }]) }.to raise_error(ArgumentError, /isn't one of this session's/)
  end

  it "keeps a card's action rules: a command or a url, a row that exists, and a plain line's own privacy" do
    actions = build(rows: [{ title: "a" }], actions: [{ label: "Docs", url: "https://example.com/d" },
                                                      { command: "/pub hi", row: 0, confirm: "Sure?" }]).actions
    expect(actions.first).to include(url: "https://example.com/d", command: nil, private: false)
    expect(actions.last).to include(label: "/pub hi", private: false, confirm: "Sure?", row: 0)
    expect { build(actions: [{ label: "x", url: "javascript:alert(1)" }]) }.to raise_error(ArgumentError, /http\(s\)/)
    expect { build(actions: [{ label: "x", command: "/pub", row: 2 }]) }.to raise_error(ArgumentError, /isn't one of the card's rows/)
    expect { build(actions: [{ label: "x", command: "/pub", title: "tip" }]) }.to raise_error(ArgumentError, /has no key title/)
  end

  it "holds 50 rows, 3 actions a row and 6 more" do
    rows = Array.new(50) { |i| { title: "r#{i}" } }
    expect(build(rows: rows, actions: Array.new(3) { { command: "/pub", row: 49 } } + Array.new(6) { { command: "/pub" } })
      .actions.size).to eq(9)
    expect { build(rows: rows + [{ title: "one more" }]) }.to raise_error(ArgumentError, "a reply has at most 50 rows")
    expect { build(rows: rows, actions: Array.new(4) { { command: "/pub", row: 0 } }) }
      .to raise_error(ArgumentError, "a reply has at most 3 actions in a row")
    expect { build(actions: Array.new(7) { { command: "/pub" } }) }.to raise_error(ArgumentError, "a reply has at most 6 actions")
  end

  it "takes a one-line secret whole, its label and note one line, and refuses a control character in it" do
    secret = build(secret: { text: "https://h/j/abc", label: "Alex's\nlink", note: "shown\tonce", qr: true }).secret
    expect(secret).to eq(text: "https://h/j/abc", label: "Alex's link", note: "shown once", qr: true)
    expect { build(secret: { text: "a\nb" }) }.to raise_error(ArgumentError, /one line, with no control characters/)
    expect { build(secret: { text: " " }) }.to raise_error(ArgumentError, /needs its text/)
    expect { build(secret: { text: "x", shown: 1 }) }.to raise_error(ArgumentError, /has no key shown/)
  end

  # Over a QR code's capacity the drawing would raise and the one-time value
  # be lost: refused when built, the bundle's error. Kept in step with
  # Web::QR (level L) and the bundled rqrcode_core.
  it "refuses a secret with qr: true over a QR code's capacity in bytes, and takes it without qr:" do
    require "samagotchi/web/qr"
    max = described_class::QR_MAX_BYTES
    expect(Samagotchi::Web::QR.try_svg("a" * max)).to start_with("<svg")
    expect(Samagotchi::Web::QR.try_svg("a" * (max + 1))).to be_nil
    expect(Samagotchi::Web::QR.try_lines("a" * (max + 1))).to eq([])

    expect(build(secret: { text: "a" * max, qr: true }).secret[:qr]).to be(true)
    message = "a reply's secret with qr: true is at most #{max} bytes (a QR code holds no more)"
    expect { build(secret: { text: "a" * (max + 1), qr: true }) }.to raise_error(ArgumentError, message)
    expect { build(secret: { text: "é" * ((max / 2) + 1), qr: true }) }.to raise_error(ArgumentError, message)
    expect(build(secret: { text: "a" * (max + 1) }).secret[:qr]).to be(false)
  end

  it "refuses a text that isn't UTF-8 (JSON couldn't send it), anywhere in the reply" do
    binary = "\xFF\xFEsecret".b
    message = "a reply's texts are UTF-8 (one is not)"
    expect { build(body: binary) }.to raise_error(ArgumentError, message)
    expect { build(secret: { text: binary }) }.to raise_error(ArgumentError, message)
    expect { build(rows: [{ title: "a", note: binary }]) }.to raise_error(ArgumentError, message)
    expect { build(actions: [{ label: binary, command: "/pub" }]) }.to raise_error(ArgumentError, message)
    expect { build(secret: { text: "\xFF".dup.force_encoding("UTF-8") }) }.to raise_error(ArgumentError, message)
    expect(build(body: "plain".b).body).to eq("plain")
  end

  it "refuses open: on a row's action: a row draws its fields in place, never a form" do
    expect { build(rows: [{ title: "a" }], actions: [{ command: "/x", row: 0, open: true, ask: ["dollars"] }]) }
      .to raise_error(ArgumentError, "a reply action in a row can't be open: (its fields open in place)")
  end

  it "names no words of it in inspect, to_s or JSON, and is frozen through" do
    reply = build(title: "TITLEMARK", body: "BODYMARK", rows: [{ title: "ROWMARK" }], secret: { text: "SECRETMARK" })
    [reply.inspect, reply.to_s, JSON.generate(reply)].each do |shown|
      expect(shown).not_to include("MARK")
    end
    expect(reply.inspect).to eq("#<Samagotchi::Plugin::Reply rows=1 actions=0 secret>")
    expect(reply).to be_frozen
    expect(reply.secret).to be_frozen
    expect(reply.rows.first).to be_frozen
  end

  describe "a command's answer (SessionCommands)" do
    let(:engine) { instance_double(Samagotchi::Engine, effective_model_ref: "m") }
    let(:session_commands) do
      Samagotchi::SessionCommands.new(engine: engine, turn_flow: instance_double(Samagotchi::TurnFlow), default_model: nil,
                                      registry: commands)
    end

    before { allow(engine).to receive(:running_command) { |_name, &block| block.call } }

    it "carries a private command's reply apart from its output, and makes a public command's reply its error" do
      reply = build(body: "SECRETMARK")
      commands.register("/give", "private", private_command: true, source: "b") { |_args| reply }
      commands.register("/leak", "public", source: "b") { |_args| reply }

      given = session_commands.run("/give")
      expect(given.to_h).to include(status: :ok, output: nil, reply: reply)
      expect(given.inspect).not_to include("SECRETMARK")

      leaked = session_commands.run("/leak")
      expect(leaked.to_h).to include(status: :error, reply: nil,
                                     output: "/leak: a reply answers only a private command (private: true); return text")
    end
  end
end

RSpec.describe "The private-echo bundle's reply", :bundle do
  let(:bundle) { load_bundle(File.expand_path("../../fixtures/private_echo_bundle", __dir__)) }

  it "comes back from the kit's command as the reply the asker gets" do
    reply = bundle.command("/preply")
    expect(reply.rows.map { |row| row[:dot] }).to eq(["on", "off", nil])
    expect(reply.secret).to include(qr: true, text: start_with("https://example.com/j/SECRETMARK"))
    expect(reply.actions.first[:ask].first).to include(name: "dollars", value: 2)
    expect(bundle.command("/preply cap p_1 3").rows.first[:sub]).to eq("cap $3")
    expect { bundle.command("/pubreply") }
      .to raise_error(Samagotchi::Plugin::CommandError, "a reply answers only a private command (private: true); return text")
  end
end
