# frozen_string_literal: true

require "spec_helper"
require "samagotchi/pages"
require "samagotchi/pages/params"

# A run's parameters: what the script declared with `param`, the values it
# was asked for, and the value each takes. The rules and each refusal, in a
# strict run (chi page run: a value or name that doesn't fit fails it) and a
# lenient one (chi web's Refresh: it falls back to the default).
RSpec.describe Samagotchi::Pages::Params do
  let(:days) { { "7" => "7 days", "14" => "14 days", "30" => "30 days" } }

  def params(asked, strict = true) = described_class.new(asked, strict)

  describe "#declare" do
    it "answers the first choice when nothing was asked — the default is the first, not the last" do
      expect(params({}).declare("days", days, "Period")).to eq("7")
    end

    it "answers the asked value when it is one of the choices" do
      expect(params({ "days" => "30" }).declare("days", days, nil)).to eq("30")
    end

    it "always answers a String" do
      expect(params({ "days" => "14" }).declare("days", days, nil)).to be_a(String)
      expect(params({}).declare("days", days, nil)).to be_a(String)
    end

    it "reads a list of values as value => value, in order" do
      param = params({})
      expect(param.declare("group", %w[model project day], nil)).to eq("model")
      expect(param.data).to eq([{ "name" => "group", "label" => "group", "value" => "model",
                                  "choices" => [{ "value" => "model", "label" => "model" },
                                                { "value" => "project", "label" => "project" },
                                                { "value" => "day", "label" => "day" }] }])
    end

    it "shows the name as the label when label: is nil, and the given label otherwise" do
      unlabeled = params({})
      unlabeled.declare("days", %w[7], nil)
      expect(unlabeled.data.first["label"]).to eq("days")

      labeled = params({})
      labeled.declare("days", %w[7], "Period")
      expect(labeled.data.first["label"]).to eq("Period")
    end

    it "gives #data as stored: name, label, the value that made the blocks, and the choices" do
      param = params({ "days" => "30" })
      param.declare("days", days, "Period")
      expect(param.data).to eq([{ "name" => "days", "label" => "Period", "value" => "30",
                                  "choices" => [{ "value" => "7", "label" => "7 days" },
                                                { "value" => "14", "label" => "14 days" },
                                                { "value" => "30", "label" => "30 days" }] }])
    end

    it "lists params in declaration order" do
      param = params({})
      param.declare("days", %w[7], nil)
      param.declare("group", %w[model], nil)
      expect(param.data.map { |entry| entry["name"] }).to eq(%w[days group])
    end

    it "takes one choice (a list built from data may have one)" do
      expect(params({}).declare("only", %w[single], nil)).to eq("single")
    end
  end

  describe "a value that is not a choice" do
    it "fails a strict run, naming the param, the value and the choices" do
      expect { params({ "days" => "90" }).declare("days", %w[7 14 30], nil) }
        .to raise_error(Samagotchi::Pages::Params::AskedRefused, 'param days is "90" (use 7, 14 or 30)')
    end

    it "names a single choice on its own" do
      expect { params({ "days" => "9" }).declare("days", %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Params::AskedRefused, 'param days is "9" (use 7)')
    end

    it "is dropped in a lenient run, which takes the default" do
      expect(params({ "days" => "90" }, false).declare("days", %w[7 14 30], nil)).to eq("7")
    end
  end

  describe "#check! — a value asked for under a name no param declared" do
    it "fails a strict run that has params, naming the choice and what it has" do
      param = params({ "dayz" => "x" })
      param.declare("days", %w[7 14], nil)
      expect { param.check! }.to raise_error(Samagotchi::Pages::Params::AskedRefused, 'the script has no param "dayz" (it has: days)')
    end

    it "fails a strict run with no params at all" do
      expect { params({ "dayz" => "x" }).check! }.to raise_error(Samagotchi::Pages::Params::AskedRefused, "the script takes no params")
    end

    it "is a no-op in a lenient run" do
      param = params({ "dayz" => "x" }, false)
      param.declare("days", %w[7 14], nil)
      expect { param.check! }.not_to raise_error
    end

    it "passes when every asked name was declared" do
      param = params({ "days" => "14" })
      param.declare("days", %w[7 14], nil)
      expect { param.check! }.not_to raise_error
    end
  end

  describe "a broken rule" do
    it "refuses a name that isn't PARAM_NAME" do
      expect { params({}).declare("Days", %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Refused,
                        'param "Days" isn\'t a valid name (lowercase letters, digits and underscores, a letter first, at most 24)')
      expect { params({}).declare("9days", %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, /isn't a valid name/)
      expect { params({}).declare("a" * 25, %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, /isn't a valid name/)
      expect { params({}).declare(:days, %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, /isn't a valid name/)
    end

    it "refuses the same name twice" do
      param = params({})
      param.declare("days", %w[7], nil)
      expect { param.declare("days", %w[14], nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days is declared twice")
    end

    it "refuses a fourth param" do
      param = params({})
      %w[a b c].each { |name| param.declare(name, %w[7], nil) }
      expect { param.declare("d", %w[7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param d is one too many (at most 3 params)")
    end

    it "refuses choices that are neither a Hash nor a list" do
      expect { params({}).declare("days", 5, nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days choices must be a Hash of value => label or a list of values")
    end

    it "refuses no choices" do
      expect { params({}).declare("days", [], nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has no choices (at least 1)")
    end

    it "refuses more than MAX_CHOICES choices" do
      expect { params({}).declare("days", %w[1 2 3 4 5 6 7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has 7 choices (at most 6)")
    end

    it "refuses a repeated choice value" do
      expect { params({}).declare("days", %w[7 14 7], nil) }
        .to raise_error(Samagotchi::Pages::Refused, 'param days has a duplicate choice "7"')
    end

    it "refuses a choice value or label that isn't 1 to MAX_CHOICE characters" do
      expect { params({}).declare("days", { "x" * 25 => "a" }, nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has a choice value that isn't 1 to 24 characters")
      expect { params({}).declare("days", { "" => "a" }, nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has a choice value that isn't 1 to 24 characters")
      expect { params({}).declare("days", { "7" => "y" * 25 }, nil) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has a choice label that isn't 1 to 24 characters")
    end

    it "refuses a label: over MAX_CHOICE characters" do
      expect { params({}).declare("days", %w[7], "y" * 25) }
        .to raise_error(Samagotchi::Pages::Refused, "param days has a label over 24 characters")
    end
  end
end
