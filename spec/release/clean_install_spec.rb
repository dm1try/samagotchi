# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "../../script/release/clean_install"

# `rake release:check`'s install step. The real install needs the network, so
# only its pieces run here.
RSpec.describe CleanInstall do
  let(:tmp) { Dir.mktmpdir("clean-install-") }

  after { FileUtils.rm_rf(tmp) }

  describe ".run_timed" do
    before { allow(described_class).to receive(:puts) }

    def run(script, limit:) = described_class.run_timed({}, ["sh", "-c", script], limit: limit, late: "too late")

    it "returns when the command ends in time" do
      expect { run("exit 0", limit: 20) }.not_to raise_error
    end

    it "fails when the command fails" do
      expect { run("exit 3", limit: 20) }.to raise_error(CleanInstall::Error, /failed.*exit 3/)
    end

    it "past the limit, fails with the caller's words and stops what the command started" do
      pids = File.join(tmp, "pids")
      expect { run("sleep 60 & echo $$ $! > #{pids}; wait", limit: 1) }.to raise_error(CleanInstall::Error, "too late")
      started = File.read(pids).split.map(&:to_i)
      expect(started.size).to eq(2)
      expect(started.select { |pid| Samagotchi::ProcessGroup.alive?(pid) }).to eq([])
    end
  end

  it "asks for the docs and lets only the install see Ruby's own gem folder, where Ruby 4.0 keeps rdoc" do
    env = described_class.env("/gems", "/home")
    expect(env["GEM_PATH"]).to eq("/gems")
    expect(described_class.install_env(env)).to eq(env.merge("GEM_PATH" => "/gems:#{Gem.default_dir}"))
    expect(described_class.install_argv("a.gem", "/gems")).to include("--document=ri").and(include("--install-dir", "/gems"))
  end

  it "fails an install that built no docs" do
    expect { described_class.check_docs!(tmp, "1.2.3") }.to raise_error(CleanInstall::Error, /built no docs/)
    FileUtils.mkdir_p(File.join(tmp, "doc/samagotchi-1.2.3/ri"))
    expect { described_class.check_docs!(tmp, "1.2.3") }.not_to raise_error
  end
end
