# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/update_lock"

RSpec.describe Samagotchi::UpdateLock do
  let(:config_home) { Dir.mktmpdir("update-lock") }
  let(:holders) { [] }

  around { |example| with_config_home(config_home) { example.run } }

  after do
    holders.each { |pid| end_holder(pid) }
    FileUtils.rm_rf(config_home)
  end

  def end_holder(pid)
    Process.kill("KILL", pid)
    Process.wait(pid)
  end

  it "is beside home.json, whatever the state home is" do
    expect(described_class.dir).to eq(File.join(config_home, "samagotchi", "update"))
    expect(described_class.dir(env: { "XDG_CONFIG_HOME" => "/c", "XDG_STATE_HOME" => "/s" })).to eq("/c/samagotchi/update")
  end

  it "refuses a second update while another process holds it, names that process, and is free once it is killed" do
    pid = spawn_lock_holder(described_class.dir)
    holders << pid

    expect(described_class.acquire(wait: 0)).to be_nil
    expect(described_class).to be_held
    expect(described_class.holder.pid).to eq(pid)

    end_holder(holders.pop)
    expect(described_class).not_to be_held
    lock = described_class.acquire(wait: 0)
    expect(lock).not_to be_nil
    expect(described_class.holder).to have_attributes(pid: Process.pid, kind: "update")
  ensure
    lock&.release
  end

  it "is not held before any update took it" do
    expect(described_class.holder).to be_nil
    expect(described_class).not_to be_held
  end

  it "reads one it can't open as not held: the update that tries to take it says why" do
    allow(Samagotchi::OwnerLock).to receive(:owner).and_raise(Errno::EACCES)
    expect(described_class).not_to be_held
  end
end
