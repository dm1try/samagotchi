# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "samagotchi/grants"
require "samagotchi/participant_view_store"

# A participant's view on disk (ParticipantViewStore): one view.json per
# grant in the session's folder, written whole, read back or not at all.
RSpec.describe Samagotchi::ParticipantViewStore do
  let(:session_dir) { Dir.mktmpdir("participant-view") }
  let(:grant_id) { "p_0123abcd" }
  let(:items) { [{ "role" => "user", "content" => "hi", "turn_id" => "t1" }, { "role" => "assistant", "content" => "ok" }] }

  after { FileUtils.rm_rf(session_dir) }

  it "reads back what it wrote, in the grant's own folder, owner-only" do
    described_class.write(session_dir, grant_id, items: items)
    view = described_class.read(session_dir, grant_id)
    expect(view.items).to eq(items)
    expect(view.drawings).to eq({})
    expect(Time.iso8601(view.written_at)).to be_within(5).of(Time.now)
    folder = File.join(session_dir, "view", "participant-#{grant_id}")
    expect(described_class.dir(session_dir, grant_id)).to eq(folder)
    expect(Dir.children(folder)).to eq(["view.json"])
    expect(File.stat(folder).mode & 0o777).to eq(0o700)
    expect(File.stat(File.join(folder, "view.json")).mode & 0o777).to eq(0o600)
    expect(described_class.read(session_dir, "p_99999999")).to be_nil
  end

  it "keeps the drawings it was given beside the items" do
    drawings = { "t1" => { "events" => [{ "type" => "turn_started", "turn_id" => "t1" }], "end" => { "type" => "turn_completed" } } }
    described_class.write(session_dir, grant_id, items: items, drawings: drawings)
    expect(described_class.read(session_dir, grant_id).drawings).to eq(drawings)
  end

  # A write still in flight as the session is deleted (its folder gone)
  # never makes the folder again.
  it "writes nothing, and makes no folder, once the session's folder is gone" do
    FileUtils.rm_rf(session_dir)
    expect(described_class.write(session_dir, grant_id, items: items)).to be_nil
    expect(File.exist?(session_dir)).to be(false)
  end

  it "replaces the view whole" do
    described_class.write(session_dir, grant_id, items: items)
    described_class.write(session_dir, grant_id, items: items.first(1))
    expect(described_class.read(session_dir, grant_id).items).to eq(items.first(1))
  end

  it "takes only a grant id: never a path made from anything else" do
    expect(described_class::GRANT_ID_RE).to eq(Samagotchi::Grants::ID_RE)
    ["../p_0123abcd", "p_0123ABCD", "p_0123abcd/..", "", nil].each do |bad|
      expect(described_class.dir(session_dir, bad)).to be_nil
      expect(described_class.read(session_dir, bad)).to be_nil
      expect { described_class.write(session_dir, bad, items: items) }.to raise_error(ArgumentError)
    end
    expect(Dir.children(session_dir)).to eq([])
  end

  it "reads a torn, garbled or other-version file, or one of another shape, as none" do
    folder = described_class.dir(session_dir, grant_id)
    FileUtils.mkdir_p(folder)
    file = File.join(folder, "view.json")
    whole = JSON.generate({ v: 1, written_at: "x", items: items, drawings: {} })
    [whole[0, whole.size / 2], "\xFF\xFE garbled", JSON.generate({ v: 2, items: items }), JSON.generate([items]),
     JSON.generate({ v: 1, items: "no" }), JSON.generate({ v: 1, items: ["text"] }),
     JSON.generate({ v: 1, items: items, drawings: [] })].each do |body|
      File.binwrite(file, body)
      expect(described_class.read(session_dir, grant_id)).to be_nil, body
    end
    expect(described_class.read(session_dir, "p_00000000")).to be_nil
  end
end
