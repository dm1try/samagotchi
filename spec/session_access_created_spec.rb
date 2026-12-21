# frozen_string_literal: true

require "spec_helper"
require "samagotchi/session_access"

RSpec.describe Samagotchi::SessionAccess::Created do
  it "exposes an empty notice array when an older server omits the field" do
    expect(described_class.new(id: "s1").notice_lines).to eq([])
  end

  it "accepts a valid notice array" do
    created = described_class.new(id: "s1", notice_lines: %w[one two])
    expect(created.notice_lines).to eq(%w[one two])
  end

  it "treats null and malformed notice fields as an empty array" do
    expect(described_class.parse_notice_lines(nil)).to eq([])
    expect(described_class.parse_notice_lines("notice")).to eq([])
    expect(described_class.parse_notice_lines(["ok", 3])).to eq([])
    expect(described_class.parse_notice_lines(["ok"])).to eq(["ok"])
    expect(described_class.new(id: "s1", notice_lines: nil).notice_lines).to eq([])
    expect(described_class.new(id: "s1", notice_lines: "notice").notice_lines).to eq([])
  end
end
