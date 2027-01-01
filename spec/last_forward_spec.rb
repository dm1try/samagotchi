# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"

require "samagotchi/last_forward"

# The last message a session forwarded, which chi web's `last` follows.
RSpec.describe Samagotchi::LastForward do
  around do |example|
    Dir.mktmpdir("last-forward") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  let(:state_dir) { File.join(@tmp, "samagotchi", "sessions") }
  let(:from) { "11111111-1111-4111-8111-111111111111" }
  let(:to) { "22222222-2222-4222-8222-222222222222" }

  it "keeps from, to and when beside the sessions folder, written whole, readable by the owner only" do
    described_class.record(from: from, to: to, state_dir: state_dir, at: Time.utc(2027, 1, 1, 10, 31))

    path = described_class.path(state_dir: state_dir)
    expect(path).to eq(File.join(@tmp, "samagotchi", "last_forward.json"))
    expect(JSON.parse(File.read(path))).to eq("from" => from, "to" => to, "at" => "2027-01-01T10:31:00.000Z")
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(described_class.read(state_dir: state_dir)).to eq(described_class::Entry.new(from: from, to: to, at: Time.utc(2027, 1, 1, 10, 31)))
  end

  it "reads nothing from a missing, corrupt or foreign file" do
    expect(described_class.read(state_dir: state_dir)).to be_nil
    path = described_class.path(state_dir: state_dir)
    FileUtils.mkdir_p(File.dirname(path))
    at = "2027-01-01T10:31:00.000Z"
    ["{not json", "[1]", JSON.generate(from: from, to: "../etc", at: at), JSON.generate(from: from, to: to),
     JSON.generate(from: from, to: to, at: "soon"), JSON.generate(from: from, to: to, at: 5)].each do |text|
      File.write(path, text)
      expect(described_class.read(state_dir: state_dir)).to be_nil, text
    end
  end

  it "never fails the forward: a write that can't happen is logged" do
    allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::EACCES)
    expect(Samagotchi::Log).to receive(:warn).with(:turn, "last_forward_write_failed", hash_including(:msg))
    expect { described_class.record(from: from, to: to, state_dir: state_dir) }.not_to raise_error
  end
end
