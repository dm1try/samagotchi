# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "samagotchi/panes"

# Panes, read-only (Build 1): find the kitty window a pid runs in, its title, and show it. kitty @ is
# spec/fixtures/desktop/fake_kitty; no real kitty is reached. docs/internals/panes.md.
RSpec.describe Samagotchi::Panes do
  # Short: a unix socket path has a ~104-byte limit.
  let(:tmp) { File.realpath(Dir.mktmpdir("pn", "/tmp")) }
  let(:sock_dir) { File.join(tmp, "s").tap { |d| FileUtils.mkdir_p(d) } }
  let(:ls_dir) { File.join(tmp, "ls").tap { |d| FileUtils.mkdir_p(d) } }
  let(:log) { File.join(tmp, "kitty.log") }
  let(:fake) { File.expand_path("fixtures/desktop/fake_kitty", __dir__) }
  let(:base) { "kitty.${KITTY_PID}" }
  let(:listen_on) { "unix:#{sock_dir}/#{base}" }
  # As a worker under launchd would have it, but for the fake's own needs; KITTY_* set to show they are dropped.
  let(:env) do
    { "FAKE_KITTY_LOG" => log, "FAKE_KITTY_LS" => ls_dir, "PATH" => ENV.fetch("PATH"), "HOME" => tmp,
      "KITTY_PID" => "999", "KITTY_WINDOW_ID" => "5", "KITTY_LISTEN_ON" => "unix:/tmp/other" }
  end
  let(:panes) { described_class.new(listen_on: listen_on, binary: fake, env: env) }

  after { FileUtils.remove_entry(tmp) }

  def socket(name) = UNIXServer.new(File.join(sock_dir, name)).close

  def window(id, *processes, title: "t#{id}", cwd: "/w/p#{id}", pid: 100 + id)
    { "id" => id, "title" => title, "cwd" => cwd, "pid" => pid,
      "foreground_processes" => processes.map { |cmd, ppid| { "cmdline" => cmd, "pid" => ppid } } }
  end

  def canned(name, *windows)
    File.write(File.join(ls_dir, "#{name}.json"), JSON.generate([{ "id" => 1, "tabs" => [{ "windows" => windows }] }]))
  end

  def calls = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line) } : []

  before do
    %w[-1 -2 -3].each { |suffix| socket("#{base}#{suffix}") }
    socket("other-1")
    File.write(File.join(sock_dir, "#{base}-4"), "") # a file, not a socket
    # A login wrapper (the window's pid) runs fish, which runs Claude: the window's foreground has Claude's pid.
    canned("#{base}-1", window(1, [["-fish"], 7001], [["claude", "--resume"], 7002], title: "✳ Daily review", pid: 7000),
           window(2, [["/bin/sh", "/usr/local/bin/coord-pane"], 7100], [["claude"], 7101], [%w[caffeinate -i], 7102],
                  title: "✳ coordinator", cwd: "/w/samagotchi"))
    canned("#{base}-2", window(7, [["claude"], 7200], title: "plain"))
    canned("other-1", window(9, [["claude"], 7300]))
    # -3 has no canned ls: a socket a dead kitty left.
  end

  it "lists the windows of every live socket listen_on names (${KITTY_PID} kept literal), with their pids" do
    keys = panes.list.map(&:key)

    expect(keys).to eq(["#{sock_dir}/#{base}-1#1", "#{sock_dir}/#{base}-1#2", "#{sock_dir}/#{base}-2#7"])
    expect(calls.map { |c| c["argv"].last(1) }).to all(eq(["ls"]))
    expect(calls.map { |c| c["kitty_env"] }).to all(eq({}))
  end

  it "finds a pid's window by its foreground processes (never the window's own pid), titled as the helper does" do
    expect(panes.find(pid: 7002)).to have_attributes(key: "#{sock_dir}/#{base}-1#1", title: "Daily review", cwd: "/w/p1")
    expect(panes.find(pid: 7101)).to have_attributes(title: "coordinator", cwd: "/w/samagotchi")
    expect(panes.find(pid: 7000)).to be_nil
    expect(panes.find(pid: 7300)).to be_nil # another listen_on's kitty
    expect(panes.find(pid: 0)).to be_nil
  end

  it "shows a window: focus-window on its own socket, with no KITTY_* in kitty's env" do
    pane = panes.find(pid: 7200)

    expect(panes.show(pane)).to be(true)

    focus = calls.find { |c| c["argv"].include?("focus-window") }
    expect(focus["argv"]).to eq(["@", "--to", "unix:#{sock_dir}/#{base}-2", "focus-window", "--match", "id:7"])
    expect(focus["kitty_env"]).to eq({})
  end

  it "says false for a window that is gone" do
    pane = panes.find(pid: 7200)
    canned("#{base}-2")

    expect(panes.show(pane)).to be(false)
  end

  it "finds nothing with no kitty: listen_on unset or not unix:, the binary missing, no socket" do
    expect(described_class.new(listen_on: nil, binary: fake, env: env).list).to eq([])
    expect(described_class.new(listen_on: "tcp:localhost:1234", binary: fake, env: env).list).to eq([])
    expect(described_class.new(listen_on: listen_on, binary: File.join(tmp, "no-kitty"), env: env).find(pid: 7002)).to be_nil
    expect(described_class.new(listen_on: "unix:#{tmp}/none/kitty", binary: fake, env: env).list).to eq([])
  end

  it "reads a listen_on with {kitty_pid}, ~ and $VAR, as kitty.conf writes it" do
    socket("k-42.sock")
    canned("k-42.sock", window(3, [["claude"], 7400]))
    found = described_class.new(listen_on: "unix:$SOCKS/k-{kitty_pid}.sock", binary: fake, env: env.merge("SOCKS" => sock_dir))

    expect(found.find(pid: 7400)).to have_attributes(key: "#{sock_dir}/k-42.sock#3")
  end

  it "reads kitty.listen_on and kitty.binary from the config each time (Config.get is live)" do
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("kitty.listen_on").and_return(listen_on)
    allow(Samagotchi::Config).to receive(:get).with("kitty.binary").and_return(fake)

    expect(described_class.from_config(env: env).find(pid: 7002)&.title).to eq("Daily review")
  end
end
