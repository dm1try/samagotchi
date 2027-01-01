# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"
require "samagotchi/projects"

RSpec.describe Samagotchi::Projects do
  around do |example|
    Dir.mktmpdir("projects") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  def project(name)
    root = File.join(@tmp, name)
    FileUtils.mkdir_p(File.join(root, ".chi"))
    File.write(File.join(root, Samagotchi::MemoryPaths::MARKER), "")
    root
  end

  it "groups valid project roots and adds empty extra roots" do
    alpha = project("alpha")
    beta = project("beta")
    empty = project("empty")
    rows = described_class.group([
      { root: alpha, updated_at: "2027-01-01T10:00:00Z", waiting: true },
      { root: alpha, updated_at: "2027-01-01T12:00:00Z", waiting: false },
      { root: beta, updated_at: "2027-01-01T11:00:00Z", waiting: true }
    ], extra_roots: [empty])

    expect(rows).to contain_exactly(
      { name: "alpha", root: alpha, sessions: 2, waiting: 1, updated_at: "2027-01-01T12:00:00Z" },
      { name: "beta", root: beta, sessions: 1, waiting: 1, updated_at: "2027-01-01T11:00:00Z" },
      { name: "empty", root: empty, sessions: 0, waiting: 0, updated_at: nil }
    )
  end

  it "checks each root once when several sessions share it" do
    root = project("alpha")
    allow(described_class).to receive(:valid_root?).and_call_original

    described_class.group([
      { root: root, updated_at: "2027-01-01T10:00:00Z", waiting: false },
      { root: root, updated_at: "2027-01-01T11:00:00Z", waiting: true }
    ])

    expect(described_class).to have_received(:valid_root?).with(root).once
  end

  it "recognizes only a folder that is its own project root" do
    root = project("alpha")
    sub = File.join(root, "lib")
    FileUtils.mkdir_p(sub)

    expect(described_class.valid_root?(root)).to be(true)
    expect(described_class.valid_root?(sub)).to be(false)
    expect(described_class.valid_root?(File.join(@tmp, "gone"))).to be(false)
    expect(described_class.valid_root?(nil)).to be(false)
  end
end
