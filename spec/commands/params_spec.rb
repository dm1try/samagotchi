# frozen_string_literal: true

require "json"
require "samagotchi/commands/params"

# A command's declared fields (chi.command params:, docs/plugins.md): the
# grammar of a typed line, the check of values sent by name, and the load
# errors of a declaration.
RSpec.describe Samagotchi::Commands::Params do
  # The plan's two commands, as the participants bundle will declare them.
  let(:share) do
    described_class.build("/share", name: { required: true, rest: true, max: 64, placeholder: "Who (Alex)" },
                                    expires: { choices: { "1d" => "1 day", "3d" => "3 days", "7d" => "7 days" },
                                               default: "7d", label: "Expires" },
                                    cap: { type: "number", label: "Cap $" },
                                    email: { placeholder: "Their account", help: "The link opens only for them.", input: "email" })
  end
  let(:participants) do
    described_class.build("/participants", action: { enum: %w[list cap revoke], default: "list" },
                                           who: {}, dollars: { type: "number", label: "Cap $" })
  end

  describe "a typed line (the test table)" do
    it "/share Alex Smith --expires 3d --cap 2" do
      expect(share.values(text: "Alex Smith --expires 3d --cap 2"))
        .to eq("name" => "Alex Smith", "expires" => "3d", "cap" => 2)
    end

    it "/participants" do
      expect(participants.values(text: "")).to eq("action" => "list")
    end

    it "/participants revoke p_ab12cd, and revoke with no id" do
      expect(participants.values(text: "revoke p_ab12cd")).to eq("action" => "revoke", "who" => "p_ab12cd")
      expect(participants.values(text: "revoke")).to eq("action" => "revoke")
    end

    it "/participants cap p_ab12cd 5" do
      expect(participants.values(text: "cap p_ab12cd 5")).to eq("action" => "cap", "who" => "p_ab12cd", "dollars" => 5)
    end

    it "keeps a quoted name together, takes a new line as white space, and an option before the words" do
      expect(share.values(text: "--cap 2.5 'Alex Smith'")).to eq("name" => "Alex Smith", "cap" => 2.5, "expires" => "7d")
      expect(share.values(text: "Alex\nSmith")).to include("name" => "Alex Smith")
    end

    it "ends option parsing at a bare --, leaving later option-looking words as values" do
      expect(share.values(text: "--expires 3d -- Alex --cap 2"))
        .to eq("name" => "Alex --cap 2", "expires" => "3d")
    end

    it "keeps a later bare -- as a loose word" do
      expect(share.values(text: "-- Alex -- Smith")).to eq("name" => "Alex -- Smith", "expires" => "7d")
    end

    it "takes a value a form doesn't offer (choices: are the form's, not a rule)" do
      expect(share.values(text: "Alex --expires 30d")).to include("expires" => "30d")
    end

    it "returns a frozen Hash with String keys" do
      values = share.values(text: "Alex")
      expect(values).to be_frozen
      expect(values.keys).to all(be_a(String))
    end
  end

  describe "a bad value: an error that names the field, never its value" do
    {
      "Alex --cap two" => "cap: a number, like 2 or 2.50",
      "--cap 2" => "name: required",
      "Alex --cap" => "--cap: needs a value",
      "Alex --yes" => "unknown option --yes (--name, --expires, --cap, --email)",
      "Alex --cap 1 --cap 2" => "cap: given twice",
      "O'Brien" => "a quote is not closed (put a \\ before a ' that is part of a word)",
      "#{"x" * 65} " => "name: at most 64 characters"
    }.each do |text, message|
      it "#{text[0, 30].inspect}: #{message}" do
        expect { share.values(text: text) }.to raise_error(described_class::Invalid, message)
      end
    end

    it "a value outside enum:, and words left over" do
      expect { participants.values(text: "drop p_1") }.to raise_error(described_class::Invalid, "action: one of list, cap, revoke")
      expect { participants.values(text: "cap p_1 5 more") }.to raise_error(described_class::Invalid, "1 word too many")
    end
  end

  describe "values sent by name (a form's)" do
    it "checks and coerces them as a typed line's: a JSON number or its text alike" do
      expect(share.values(given: { "name" => "Alex", "cap" => 2 })).to eq("name" => "Alex", "cap" => 2, "expires" => "7d")
      expect(share.values(given: { name: "Alex", cap: "2" })).to include("cap" => 2)
    end

    it "takes a blank field as not given" do
      expect(share.values(given: { "name" => "Alex", "cap" => "", "email" => " " })).to eq("name" => "Alex", "expires" => "7d")
    end

    it "refuses an unknown name, a wrong type, a missing required one, and words beside them" do
      expect { share.values(given: { "name" => "A", "nick" => "x" }) }.to raise_error(described_class::Invalid, /\Anick: no such field/)
      expect { share.values(given: { "name" => "A", "cap" => true }) }.to raise_error(described_class::Invalid, "cap: a number, like 2 or 2.50")
      expect { share.values(given: { "cap" => 1 }) }.to raise_error(described_class::Invalid, "name: required")
      expect { share.values(text: "Alex", given: { "name" => "A" }) }
        .to raise_error(described_class::Invalid, "send the fields by name or as words, not both")
      expect { share.values(given: "Alex") }.to raise_error(described_class::Invalid, /must be an object/)
    end

    it "types a boolean" do
      params = described_class.build("/x", all: { type: "boolean" })
      expect(params.values(given: { "all" => true })).to eq("all" => true)
      expect(params.values(text: "--all")).to eq("all" => true)
      expect(params.values(text: "--all false")).to eq("all" => false)
      expect { params.values(given: { "all" => "maybe" }) }.to raise_error(described_class::Invalid, "all: true or false")
    end
  end

  describe "a declaration chi won't load" do
    {
      [{ "Name" => {} }] => "/x: params: Name: a field's name is a-z, digits and _ (at most 24)",
      [{ a: { kind: "x" } }] => "/x: params: a: unknown key kind (type, required, enum, default, label, placeholder, " \
                                "help, description, max, choices, rest, input)",
      [{ a: { type: "date" } }] => "/x: params: a: type must be string, number, boolean",
      [{ a: { type: "number", rest: true } }] => "/x: params: a: rest: true is for a text",
      [{ a: { rest: true }, b: { rest: true } }] => "/x: params: at most one rest: true field",
      [{ a: { enum: %w[x y], default: "z" } }] => "/x: params: a: one of x, y",
      [{ a: { max: 0 } }] => "/x: params: a: max must be a positive Integer",
      [{ a: { input: "phone" } }] => "/x: params: a: input must be email",
      [{ a: { type: "number", input: "email" } }] => "/x: params: a: input is for a text",
      [(1..9).to_h { |n| [:"f#{n}", {}] }] => "/x: params: at most 8 fields"
    }.each do |(declaration), message|
      it message do
        expect { described_class.build("/x", declaration) }.to raise_error(described_class::Invalid, message)
      end
    end

    it "names a field as a page's param does (Pages::PARAM_NAME)" do
      require "samagotchi/pages"
      expect(described_class::NAME).to eq(Samagotchi::Pages::PARAM_NAME)
    end
  end

  it "lists each field for a form and /help, and the terminal's copy reads it back" do
    expect(share.listing.first).to eq(name: "name", type: "string", required: true, placeholder: "Who (Alex)", max: 64, rest: true)
    copy = described_class.from_listing(JSON.parse(JSON.generate(share.listing)))
    expect(copy.names).to eq(%w[name expires cap email])
    expect(copy.values(text: "Alex --cap 2")).to include("name" => "Alex", "cap" => 2)
    # input: "email" is a hint for a screen: listed and kept, never checked.
    expect(share.listing.last).to include(input: "email")
    expect(copy.fields.last.input).to eq("email")
    expect(share.values(text: "Alex --email not-an-address")).to include("email" => "not-an-address")
  end

  it "formats command usage and explains each field in declaration order" do
    params = described_class.build(
      "/share",
      name: { required: true, rest: true, description: "who the link is for" },
      expires: { default: "3d", choices: { "1d" => "one day", "3d" => "three days" }, help: "when it expires" },
      cap: { type: "number", label: "dollars their turns may cost you" },
      identity: { placeholder: "EMAIL", description: "the account allowed to open the link" },
      active: { type: "boolean" }
    )

    expect(params.usage("/share"))
      .to eq("/share NAME [--expires 3d] [--cap N] [--identity EMAIL] [--active]")
    expect(params.field_lines).to eq([
      "  name      who the link is for",
      "  expires   when it expires (1d, 3d)",
      "  cap       dollars their turns may cost you",
      "  identity  the account allowed to open the link",
      "  active"
    ])
  end

  it "uses a form placeholder as a usage value only when it is one token" do
    params = described_class.build(
      "/x",
      identity: { placeholder: "Their account (alex@example.com)" },
      account: { placeholder: "EMAIL" },
      count: { type: "number" },
      name: {}
    )

    expect(params.usage("/x"))
      .to eq("/x [--identity IDENTITY] [--account EMAIL] [--count N] [--name TEXT]")
  end

  it "cuts a long description at a word so a field line stays readable" do
    params = described_class.build("/x", field: { description: "a phrase " * 20 })

    expect(params.field_lines.first.length).to be <= 100
    expect(params.field_lines.first).to end_with("...")
    expect(params.field_lines.first).not_to match(/ph\.\.\.\z/)
  end

  it "cuts a long choices list so each field line stays at most 100 characters" do
    params = described_class.build(
      "/x",
      choice: { choices: (1..30).to_h { |number| ["value#{number}", "Value #{number}"] } }
    )

    expect(params.field_lines.first.length).to be <= 100
    expect(params.field_lines.first).to include("…")
  end
end
