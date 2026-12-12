# frozen_string_literal: true

require "spec_helper"
require "samagotchi/shown_text"
require "samagotchi/reload_command/line"

# ShownText: text shown as its bytes are, on one line.
RSpec.describe Samagotchi::ShownText do
  it "escapes control characters as Ruby writes them and what can't be seen as \\uXXXX" do
    bs = "\\"
    expect(described_class.escape("a\nb\e[31m")).to eq("a#{bs}nb#{bs}e[31m")
    expect(described_class.escape("left\u202Eright\u200B")).to eq("left#{bs}u202Eright#{bs}u200B")
    expect(described_class.escape("line\u2028para\u2029")).to eq("line#{bs}u2028para#{bs}u2029")
    expect(described_class.escape("no\u00A0break")).to eq("no#{bs}u00A0break")
  end

  it "leaves plain text, plain spaces and other letters as they are" do
    expect(described_class.escape("/w/my probe/café")).to eq("/w/my probe/café")
    expect(described_class.escape(nil)).to eq("")
  end

  it "is the set /reload refuses in a path" do
    expect(Samagotchi::ReloadCommand::Line::UNSEEN).to equal(described_class::UNSEEN)
  end
end
