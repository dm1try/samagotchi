# frozen_string_literal: true

require "spec_helper"
require "support/test_backend"
require "tmpdir"
require "fileutils"
require "samagotchi/engine"

RSpec.describe "muted memory names" do
  around do |example|
    Dir.mktmpdir("mute-names") do |tmp|
      with_config_home(File.join(tmp, "config")) { example.run }
    end
  end

  let(:tool_host) { test_tool_host }
  let(:dir) { Samagotchi::Tools::MemoryRead.memories_dir("system") }

  before do
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "notes.md"), "base secret")
    File.write(File.join(dir, "notes.model.md"), "overlay secret")
    File.write(File.join(dir, "notes.v2.md"), "dotted own body")
    File.write(File.join(dir, "other.md"), "other body")
    File.write(File.join(dir, "index.md"), <<~MD)
      - **notes** · system · 2027-01-01 — Notes
      - **notes.v2** · system · 2027-01-01 — Dotted
      - **other** · system · 2027-01-01 — Other
    MD
  end

  def read(name, muted: ["notes"])
    attach_services(tool_host, muted_memory_names: muted)
    tool_host.dispatch_tool_call(name: "memory_read", content: name, scope: "system")[:output]
  end

  it "refuses case variants of a muted memory" do
    %w[NOTES Notes].each do |name|
      out = read(name)
      expect(out).to include("Error: memory '#{name}' is muted for this session")
      expect(out).not_to include("base secret", "overlay secret")
    end
  end

  it "covers a model-key suffix, even when the dotted entry is its own memory" do
    expect(read("notes.model")).to include("muted for this session")
    expect(read("notes.v2")).to include("muted for this session")
  end

  it "lets a full dotted mute hide only that entry" do
    expect(read("notes", muted: ["notes.model"])).to include("base secret")
    expect(read("notes.model", muted: ["notes.model"])).to include("muted for this session")
  end

  it "filters a lone named index exactly like a blank-name index" do
    expect(read("index")).to eq(read(""))
  end

  it "does not apply the index alias inside a comma list" do
    out = read("index, other")
    expect(out).to include("- **notes**", "other body")
  end

  it "still refuses an explicitly muted index name" do
    expect(read("index", muted: ["index"])).to include("Error: memory 'index' is muted for this session")
  end

  it "returns the normal invalid-name error for a NUL instead of raising" do
    expect(read("bad\0x")).to include("Error: invalid memory name")
  end
end
