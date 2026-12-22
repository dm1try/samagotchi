# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

require "samagotchi/web/away/own_line"

# The owner's last line in a session (Web::Away::OwnLine): "You wrote: …".
RSpec.describe Samagotchi::Web::Away::OwnLine do
  around do |example|
    Dir.mktmpdir("own-line") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  let(:lines) { described_class.new(state_dir: @tmp) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: @tmp) }
  let(:at) { "2026-12-22T12:00:00.000Z" }

  def save(*messages)
    session.messages = messages
    session.save(state_dir: @tmp)
    lines.of(session.id)
  end

  it "is the newest line the owner wrote, on one line, passing by everyone else's" do
    line = save({ role: "user", content: "first", at: at },
                { role: "user", content: "> quoted\n\nmake it   short", at: at, turn_id: "t1" },
                { role: "model", content: "Done." },
                { role: "user", content: "by a guest", author: "p:alex" },
                { role: "user", content: "by an agent", client_id: "agent:claude" },
                { role: "user", content: "by a schedule", client_id: "system:schedule:x" },
                { role: "user", kind: "steer", source: "loop-guard", content: "stop looping" },
                { role: "user", content: "!(ls)\nREADME" })
    expect(line).to eq(described_class::Line.new(text: "quoted make it short", at: Time.utc(2026, 12, 22, 12)))
  end

  it "has no time for a line saved without one, cuts a long one, and is read again once the file changed" do
    expect(save({ role: "user", content: "x" * 300 })).to have_attributes(at: nil, text: "#{"x" * 199}…")
    expect(save({ role: "user", content: "x" * 300 }, { role: "user", content: "now" }).text).to eq("now")
  end

  it "reads an unchanged file once" do
    save({ role: "user", content: "hi" })
    allow(Samagotchi::SessionMessages).to receive(:read).and_call_original
    3.times { expect(lines.of(session.id).text).to eq("hi") }
    expect(Samagotchi::SessionMessages).not_to have_received(:read)
  end

  it "is none without a line of the owner's, or a file" do
    expect(save({ role: "model", content: "hello" })).to be_nil
    expect(lines.of("nobody")).to be_nil
  end
end
