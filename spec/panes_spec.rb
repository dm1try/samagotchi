# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "samagotchi/panes"

# Panes: find the kitty window a pid runs in, its title, and show it (Build 1); open a background tab, check it and
# paste into it (Build 2). kitty @ is spec/fixtures/desktop/fake_kitty; no real kitty is reached.
# docs/internals/panes.md.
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

  def canned(name, *windows, focused: false)
    File.write(File.join(ls_dir, "#{name}.json"),
               JSON.generate([{ "id" => 1, "is_focused" => focused, "tabs" => [{ "windows" => windows }] }]))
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

  describe "#open, #alive?, #paste (Build 2)" do
    let(:command) { ["/bin/zsh", "-l", "-c", "exec claude"] }

    def launches = calls.select { |c| c["argv"].include?("launch") }

    it "opens a background tab (a tab, keep-focus) in the kitty whose OS window is focused, and returns its ref" do
      canned("#{base}-2", window(7, [["claude"], 7200]), focused: true)

      ref = panes.open(command: command, cwd: "/w/p", title: "claude · chi 3f2a9c1e")

      expect(ref).to eq(described_class::PaneRef.new(driver: "kitty", key: "#{sock_dir}/#{base}-2#8"))
      expect(launches.map { |c| c["argv"] }).to eq([["@", "--to", "unix:#{sock_dir}/#{base}-2", "launch", "--type=tab",
                                                     "--keep-focus", "--cwd", "/w/p", "--tab-title",
                                                     "claude · chi 3f2a9c1e", *command]])
      expect(launches.first["kitty_env"]).to eq({})
      expect(panes.alive?(ref)).to be(true)
    end

    it "with no OS window focused, opens in the kitty started last (the newest socket file)" do
      File.utime(Time.now - 60, Time.now - 60, File.join(sock_dir, "#{base}-2"))

      ref = panes.open(command: command, cwd: "/w", title: "t")

      expect(ref.key).to eq("#{sock_dir}/#{base}-1#3")
    end

    it "raises the one Unavailable when no kitty answers (listen_on unset, no socket, the binary missing)" do
      message = "kitty isn't running or `kitty.listen_on` isn't set"
      [described_class.new(listen_on: nil, binary: fake, env: env),
       described_class.new(listen_on: "unix:#{tmp}/none/kitty", binary: fake, env: env),
       described_class.new(listen_on: listen_on, binary: File.join(tmp, "no-kitty"), env: env)].each do |none|
        expect { none.open(command: command, cwd: "/w", title: "t") }.to raise_error(described_class::Unavailable, message)
      end
      expect(launches).to eq([])
    end

    it "raises when kitty doesn't open it" do
      env["FAKE_KITTY_LAUNCH_FAILS"] = "1"

      expect { panes.open(command: command, cwd: "/w", title: "t") }.to raise_error(described_class::Error, "kitty didn't open the tab")
    end

    it "pastes as the helper's KittyRunner#send: the window checked, one bracketed paste on stdin, then Enter" do
      ref = described_class::PaneRef.new(driver: "kitty", key: "#{sock_dir}/#{base}-2#7")

      expect(panes.paste(ref, "pair with chi\e[201~ now")).to be(true)

      sent = calls.map { |c| c["argv"].drop(3) }
      expect(sent).to eq([["ls", "--match", "id:7"], ["send-text", "--match", "id:7", "--bracketed-paste=disable", "--stdin"],
                          ["send-key", "--match", "id:7", "enter"]])
      expect(calls[1]["stdin"]).to eq("\e[200~pair with chi now\e[201~")
    end

    it "pastes without Enter, and nothing into a window that is gone" do
      ref = described_class::PaneRef.new(driver: "kitty", key: "#{sock_dir}/#{base}-2#7")
      expect(panes.paste(ref, "x", enter: false)).to be(true)
      expect(calls.map { |c| c["argv"][3] }).to eq(%w[ls send-text])

      gone = described_class::PaneRef.new(driver: "kitty", key: "#{sock_dir}/#{base}-2#99")
      expect(panes.paste(gone, "x")).to be(false)
      expect(panes.alive?(gone)).to be(false)
      expect(calls.map { |c| c["argv"][3] }).to eq(%w[ls send-text ls ls])
    end

    it "refuses a ref whose socket listen_on doesn't name (a forged state file): no kitty @ at it" do
      UNIXServer.new(File.join(tmp, "evil")).close
      forged = described_class::PaneRef.new(driver: "kitty", key: "#{tmp}/evil#7")
      canned("evil", window(7, [["fish"], 1]))

      expect(panes.alive?(forged)).to be(false)
      expect(panes.show(forged)).to be(false)
      expect(panes.paste(forged, "rm -rf ~")).to be(false)
      expect(calls).to eq([])
    end

    it "round-trips a ref through its hash and takes no other" do
      ref = described_class::PaneRef.new(driver: "kitty", key: "/tmp/kitty-1#4")

      expect(described_class::PaneRef.from_h(ref.to_h)).to eq(ref)
      expect(described_class::PaneRef.from_h({ "driver" => "tmux", "key" => "/tmp/k#4" })).to be_nil
      expect(described_class::PaneRef.from_h({ "driver" => "kitty", "key" => "/tmp/k" })).to be_nil
      expect(described_class::PaneRef.from_h("x")).to be_nil
    end
  end

  # /claude start next to the session's attached chi TUI (peer-start-pane): the window it marked, a launch there.
  describe "#find_var, #open next_to:" do
    let(:command) { ["/bin/zsh", "-l", "-c", "exec claude"] }
    let(:sid) { "3f2a9c1e-0000-4000-8000-000000000001" }

    def launches = calls.select { |c| c["argv"].include?("launch") }

    def marked(id, pid, mark: "#{sid}:#{pid}", **opts)
      window(id, [%w[ruby chi], pid], **opts).merge("user_vars" => { "chi_session" => mark })
    end

    # One OS window, a tab per entry: [layout, focused, windows].
    def tabs(name, *entries)
      File.write(File.join(ls_dir, "#{name}.json"),
                 JSON.generate([{ "id" => 1, "is_focused" => true, "tabs" => entries.map do |layout, focused, windows|
                   { "layout" => layout, "is_focused" => focused, "windows" => windows }
                 end }]))
    end

    it "reads each window's user vars and its tab's layout and focus from ls" do
      tabs("#{base}-1", ["splits", true, [marked(1, 8001)]], ["fat", false, [window(2)]])

      one, two = panes.list.first(2)
      expect(one).to have_attributes(vars: { "chi_session" => "#{sid}:8001" }, tab_layout: "splits", tab_focused: true)
      expect(two).to have_attributes(vars: {}, tab_layout: "fat", tab_focused: false)
      expect(panes.find(pid: 7200)).to have_attributes(vars: {}, tab_layout: "", tab_focused: false) # ls without them
    end

    it "finds the session's marked window only while the marking TUI's pid runs in it, the focused tab's first" do
      tabs("#{base}-1", ["fat", false, [marked(1, 8001)]], ["tall", true, [window(2), marked(3, 8003)]],
           ["fat", false, [marked(4, 8004, mark: "#{sid}:9999")]], # a TUI killed hard: a shell runs there now
           ["fat", false, [marked(5, 8005, mark: "x#{sid}:8005")]], ["fat", false, [marked(6, 8006, mark: sid)]])

      expect(panes.find_var("chi_session", sid).key).to eq("#{sock_dir}/#{base}-1#3")

      tabs("#{base}-1", ["fat", false, [marked(1, 8001)]], ["tall", true, [marked(4, 8004, mark: "#{sid}:9999")]])
      expect(panes.find_var("chi_session", sid).key).to eq("#{sock_dir}/#{base}-1#1")
      expect(panes.find_var("chi_session", "3f2a.*")).to be_nil # the id is matched as text, anchored
      expect(panes.find_var("chi_session", "")).to be_nil
      expect(panes.find_var("chi_session", "other")).to be_nil
    end

    it "opens a window in the marked window's tab, on its own socket: a split in the splits layout" do
      tabs("#{base}-1", ["splits", false, [marked(1, 8001)]])
      chi = panes.find_var("chi_session", sid)

      ref = panes.open(command: command, cwd: "/w/p", title: "claude · chi 3f2a9c1e", next_to: chi)

      expect(ref).to eq(described_class::PaneRef.new(driver: "kitty", key: "#{sock_dir}/#{base}-1#2"))
      expect(launches.map { |c| c["argv"] }).to eq([["@", "--to", "unix:#{sock_dir}/#{base}-1", "launch", "--type=window",
                                                     "--match", "window_id:1", "--next-to", "id:1", "--location=split",
                                                     "--keep-focus", "--cwd", "/w/p", *command]])
      expect(launches.first["kitty_env"]).to eq({})
      expect(panes.alive?(ref)).to be(true)
    end

    it "takes the layout's slot after it in any other layout (fat, tall…)" do
      tabs("#{base}-1", ["fat", false, [marked(1, 8001)]])

      panes.open(command: command, cwd: "/w", title: "t", next_to: panes.find_var("chi_session", sid))

      expect(launches.first["argv"]).to include("--location=neighbor")
    end

    it "raises SplitFailed when kitty refuses it (the window gone, a kitty without --next-to), Error on a timeout" do
      tabs("#{base}-1", ["fat", false, [marked(1, 8001)]])
      chi = panes.find_var("chi_session", sid)
      tabs("#{base}-1", ["fat", false, [window(2)]])

      expect { panes.open(command: command, cwd: "/w", title: "t", next_to: chi) }.to raise_error(described_class::SplitFailed)

      tabs("#{base}-1", ["fat", false, [marked(1, 8001)]])
      old_kitty = described_class.new(listen_on: listen_on, binary: fake, env: env.merge("FAKE_KITTY_SPLIT_FAILS" => "1"))
      expect { old_kitty.open(command: command, cwd: "/w", title: "t", next_to: chi) }.to raise_error(described_class::SplitFailed)

      slow = described_class.new(listen_on: listen_on, binary: fake, env: env.merge("FAKE_KITTY_LAUNCH_SLEEP" => "5"))
      # Past the fake kitty's Ruby start (it logs its argv first; a slow CI
      # runner takes over 0.3 s), well short of its 5 s launch sleep.
      stub_const("#{described_class}::LAUNCH_SECONDS", 1.5)
      expect { slow.open(command: command, cwd: "/w", title: "t", next_to: chi) }
        .to raise_error(an_instance_of(described_class::Error).and(having_attributes(message: "kitty didn't open the window")))
    end

    it "launches next to no window on a socket listen_on doesn't name" do
      UNIXServer.new(File.join(tmp, "evil")).close
      forged = panes.find(pid: 7200).with(key: "#{tmp}/evil#7")

      expect { panes.open(command: command, cwd: "/w", title: "t", next_to: forged) }.to raise_error(described_class::SplitFailed)
      expect(launches).to eq([])
    end
  end

  it "writes the user-var escape kitty reads: the value base64, no = to unset it" do
    expect(described_class::Kitty.user_var("chi_session", "s1:42")).to eq("\e]1337;SetUserVar=chi_session=czE6NDI=\a")
    expect(described_class::Kitty.user_var("chi_session", nil)).to eq("\e]1337;SetUserVar=chi_session\a")
    expect(described_class.session_mark("s1", 42)).to eq("s1:42")
  end
end
