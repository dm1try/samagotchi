# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_now/job"

RSpec.describe Samagotchi::RunningNow::Job do
  def job(**fields) = described_class.new(id: "task:1", backend: :process, actor: "model", label: "x", **fields)

  it "is a plain running job by default: no stop, no pid, no parent" do
    expect(job).to have_attributes(state: :running, elapsed_ms: nil, parent: nil, blocks: nil, waits_for: nil, stop: false, pid: nil)
  end

  it "makes its label one line, without secrets, whoever builds it" do
    label = job(label: "curl -H 'Authorization: Bearer abcdef123456'\n  https://x.test  \xFF").label

    expect(label).to start_with("curl -H 'Authorization: Bearer [redacted]' https://x.test")
    expect(label).to be_valid_encoding
  end

  it "redacts before it cuts, so a secret across the cut leaves no half" do
    secret = "ghp_#{"a1B2" * 9}"
    label = job(label: "#{"x" * 185} #{secret}").label

    expect(label.length).to be <= described_class::LABEL_CHARS
    expect(label).not_to include("ghp_")
  end

  it "cuts a long label with an ellipsis inside the limit" do
    expect(job(label: "é" * 500).label).to eq("#{"é" * 199}…")
  end

  it "counts elapsed_ms from an iso8601 time, never below 0, nil for none" do
    now = Time.iso8601("2026-12-23T10:00:05Z")

    expect(described_class.elapsed_ms("2026-12-23T10:00:00.500Z", now: now)).to eq(4500)
    expect(described_class.elapsed_ms("2026-12-23T11:00:00Z", now: now)).to eq(0)
    expect([nil, "", "soon"].map { |text| described_class.elapsed_ms(text, now: now) }).to all(be_nil)
  end
end
