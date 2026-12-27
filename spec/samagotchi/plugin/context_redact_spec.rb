# frozen_string_literal: true

require "spec_helper"
require "json"
require "samagotchi/testing/rspec"

# ctx.redact(text): a text without its secrets, by Redact's rules
# (spec/redact_spec.rb has the shapes), through a test kit's real
# Plugin::Context.
RSpec.describe "ctx.redact", :bundle do
  let(:ctx) { shipped_bundle("loop-guard").ctx }
  let(:key) { "sk-ant-#{"a1" * 12}" }

  it "takes out key shapes, named values and the home folder, and keeps the session's folder" do
    bundle_cwd = "/work/acme"
    text = "#{key} token=abc123 in #{Dir.home}/notes and #{bundle_cwd}/a.rb"
    expect(ctx.redact(text)).to eq("[redacted] token=[redacted] in ~/notes and /work/acme/a.rb")
  end

  it "reads the shared redact cases as Redact does with no folder" do
    cases = JSON.parse(File.read(File.expand_path("../../fixtures/redact_cases.json", __dir__)))["cases"].map(&:first)
    viewer = Samagotchi::Redact::Viewer.new(cwd: nil)
    expect(cases.map { |text| ctx.redact(text) }).to eq(cases.map { |text| Samagotchi::Redact.text(text, viewer) })
  end

  it "returns a new string and leaves the given one as it was" do
    text = "nothing here"
    out = ctx.redact(text)
    expect(out).to eq(text)
    expect(out).not_to be(text)
    expect(out).not_to be_frozen
  end

  it "cleans bytes that aren't UTF-8 first, so they can't hide a key" do
    text = "caf\u00e9 #{key.dup.insert(10, "\xFF")}"
    [text, text.b].each do |given|
      out = ctx.redact(given)
      expect(out).to eq("caf\u00e9 [redacted]")
      expect(out.encoding).to eq(Encoding::UTF_8)
      expect(given.bytes).to eq(text.bytes)
    end
  end

  it "converts a text in another encoding, whose bytes the shapes would miss" do
    expect(ctx.redact("caf\u00e9 #{key}".encode(Encoding::UTF_16LE))).to eq("caf\u00e9 [redacted]")
    expect(ctx.redact("caf\u00e9 #{key}".encode(Encoding::ISO_8859_1))).to eq("caf\u00e9 [redacted]")
  end

  it "refuses anything but a String, without quoting it" do
    [nil, :"#{key}", [key], { text: key }].each do |value|
      expect { ctx.redact(value) }.to raise_error(ArgumentError, "ctx.redact takes a String, not #{value.class}")
    end
  end

  it "raises an error of the rules, never returns the text as it was" do
    allow(Samagotchi::Redact).to receive(:text).and_raise(Encoding::CompatibilityError, "broken")
    expect { ctx.redact(key) }.to raise_error(Encoding::CompatibilityError, "broken")
  end
end
