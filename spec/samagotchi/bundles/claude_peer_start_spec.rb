# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "digest"
require "samagotchi/testing/rspec"
require "samagotchi/peer_presence"
require "samagotchi/memory_paths"
require "samagotchi/plugin/peer_start"

# /claude start, /codex start and /claude show alone (peer-handshake Build 2; mock-up scenes 3 and 5): chi writes
# the wait, then opens a kitty window running the peer, already pairing: a pane next to the session's attached chi
# terminal (the window it marked; peer-start-pane), else a background tab. kitty is
# spec/fixtures/desktop/fake_kitty; no real kitty is reached. What matters most: a model's tool call or a chi
# send-run command can't open or paste; no kitty answering is the one Panes refusal and leaves no wait; an existing
# pairing and a missing start hook refuse before anything is written.
RSpec.describe "Starting a peer in kitty", :bundle do
  let(:tmpdir) { File.realpath(Dir.mktmpdir("cs", "/tmp")) }
  let(:state_home) { File.dirname(sandbox.state_dir) }
  let(:state_dir) { File.join(state_home, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:host) { { session_id: session.id, cwd: tmpdir, state_dir: state_dir } }
  let(:bundle) { shipped_bundle("claude-peer", host: host) }
  let(:codex) { shipped_bundle("codex-peer", host: host) }
  let(:presence) { Samagotchi::PeerPresence }
  let(:sock_dir) { File.join(tmpdir, "k").tap { |d| FileUtils.mkdir_p(d) } }
  let(:listen_on) { "unix:#{sock_dir}/kitty" }
  let(:ls_dir) { File.join(tmpdir, "ls").tap { |d| FileUtils.mkdir_p(d) } }
  let(:log) { File.join(tmpdir, "kitty.log") }
  let(:fake_kitty) { File.expand_path("../../fixtures/desktop/fake_kitty", __dir__) }
  let(:servers) { [] }
  let(:id8) { session.id[0, 8] }
  # codex-peer's hooks.json is under it (never the owner's ~/.codex).
  let(:codex_home) { File.join(tmpdir, "codex-home") }
  # Why a pane asked for opened a tab: no chi terminal of this session in kitty.
  let(:no_terminal) { "(#{Samagotchi::Plugin::Panes::NO_TERMINAL})" }

  before do
    allow(Samagotchi::Config).to receive(:get).and_call_original
    allow(Samagotchi::Config).to receive(:get).with("kitty.listen_on").and_return(listen_on)
    allow(Samagotchi::Config).to receive(:get).with("kitty.binary").and_return(fake_kitty)
    stub_const("ENV", ENV.to_h.merge("FAKE_KITTY_LS" => ls_dir, "FAKE_KITTY_LOG" => log, "SHELL" => "/bin/sh",
                                     "CODEX_HOME" => codex_home))
    # The tab's second look (a command that closes it at once) without the wait.
    Samagotchi::Plugin::PeerStart.settle_seconds = 0
  end

  after do
    Samagotchi::Plugin::PeerStart.settle_seconds = nil
    servers.each(&:close)
    FileUtils.rm_rf(tmpdir)
  end

  # One kitty with a focused OS window and window 4 (a shell the user works in).
  def kitty_running
    UNIXServer.new(File.join(sock_dir, "kitty-1")).close
    window = { "id" => 4, "title" => "fish", "cwd" => tmpdir, "pid" => 1,
               "foreground_processes" => [{ "cmdline" => ["fish"], "pid" => 1 }] }
    File.write(File.join(ls_dir, "kitty-1.json"),
               JSON.generate([{ "id" => 1, "is_focused" => true, "tabs" => [{ "windows" => [window] }] }]))
  end

  def hook_added = bundle.command("/claude install-hook --yes", user_typed: true)

  def calls = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line)["argv"].drop(3) } : []
  def launches = calls.select { |argv| argv.first == "launch" }
  def mark(peer = "claude") = presence.waiting(peer, session.id, state_dir: state_dir)
  def link(peer = "claude") = Samagotchi::PeerMailbox.link(session.id, peer, state_dir: state_dir)
  def state(peer_bundle = bundle) = JSON.parse(File.read(File.join(peer_bundle.ctx.session_dir, "state.json")))

  # The Claude the tab runs, as its start hook announces it: pid Process.pid, in window +window+.
  def claude_in_tab(window)
    path = File.join(tmpdir, "c.sock")
    servers << UNIXServer.new(path)
    entry = presence::PeerHere.new(peer: "claude", session: "c1aude01-0000-4000-8000-000000000001", address: path, cwd: tmpdir,
                                   project: Samagotchi::MemoryPaths.project_key(tmpdir), pid: Process.pid,
                                   at: Time.now.utc.iso8601)
    presence.announce!(entry, state_dir: state_dir)
    canned = JSON.parse(File.read(File.join(ls_dir, "kitty-1.json")))
    canned.first["tabs"].each do |tab|
      tab["windows"].each { |w| w["foreground_processes"] = [{ "cmdline" => ["claude"], "pid" => Process.pid }] if w["id"] == window }
    end
    File.write(File.join(ls_dir, "kitty-1.json"), JSON.generate(canned))
    bundle.ctx.peers.pair("claude", address: path, from: "Claude Code in #{tmpdir}", peer_session: entry.session)
    entry
  end

  describe "/claude start" do
    it "waits, then, with no chi terminal of this session in kitty, opens a background tab titled for the session in " \
       "its cwd, running claude through the login shell" do
      kitty_running
      hook_added

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("opened a background tab \"claude · chi #{id8}\" #{no_terminal} running `claude`: it pairs when it starts " \
               "(waiting 10 min)")

      expect(mark).to have_attributes(session: session.id, app: "Claude Code")
      expect(launches).to eq([["launch", "--type=tab", "--keep-focus", "--cwd", tmpdir, "--tab-title", "claude · chi #{id8}",
                               "/bin/sh", "-l", "-c", "exec claude"]])
      expect(state["pane"]).to include("driver" => "kitty", "key" => "#{sock_dir}/kitty-1#5", "title" => "claude · chi #{id8}")
    end

    it "runs the bundle's start_command setting, a shell line the owner may add flags to" do
      kitty_running
      custom = shipped_bundle("claude-peer", host: host, settings: { "start_command" => "claude --remote-control" })
      custom.command("/claude install-hook --yes", user_typed: true)

      custom.command("/claude start", user_typed: true)

      expect(launches.last.last(4)).to eq(["/bin/sh", "-l", "-c", "exec claude --remote-control"])
    end

    it "is refused from a chi send-run command (not typed at a UI): no wait, no tab" do
      kitty_running
      hook_added

      expect(bundle.command("/claude start")).to eq("/claude start: it opens a kitty window on your screen, so it runs only " \
                                                    "when you tap it or type it")
      expect(mark).to be_nil
      expect(launches).to eq([])
    end

    it "with kitty not running gives the one Panes refusal and leaves no wait" do
      hook_added

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("/claude start: kitty isn't running or `kitty.listen_on` isn't set")
      expect(mark).to be_nil
      expect(File.exist?(File.join(bundle.ctx.session_dir, "state.json"))).to be(false)
    end

    it "with a launch that fails leaves no wait either" do
      kitty_running
      hook_added
      ENV["FAKE_KITTY_LAUNCH_FAILS"] = "1"

      expect(bundle.command("/claude start", user_typed: true)).to eq("/claude start: kitty didn't open the tab")
      expect(mark).to be_nil
    end

    it "keeps a /claude pair wait it didn't write when the tab doesn't open" do
      hook_added
      bundle.command("/claude pair")
      before = mark

      expect(bundle.command("/claude start", user_typed: true)).to eq("/claude start: kitty isn't running or `kitty.listen_on` isn't set")
      expect(mark).to eq(before)
    end

    it "refuses a second start while the wait is open and its tab is there (a double tap): one tab" do
      kitty_running
      hook_added
      bundle.command("/claude start", user_typed: true)

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("/claude start: already starting claude · chi #{id8} in kitty (/claude show brings it to the front)")
      expect(launches.size).to eq(1)
    end

    it "serializes two starts at the same moment (commands run in parallel): one tab, the other says it is starting" do
      kitty_running
      hook_added
      Samagotchi::Plugin::PeerStart.settle_seconds = 0.2

      replies = Array.new(2) { Thread.new { bundle.command("/claude start", user_typed: true) } }.map(&:value)

      expect(launches.size).to eq(1)
      expect(replies).to contain_exactly(start_with("opened a background tab"), start_with("/claude start: already starting"))
      expect(state["pane"]["key"]).to eq("#{sock_dir}/kitty-1#5")
    end

    it "says the tab closed at once (its command not found) and leaves no wait" do
      kitty_running
      hook_added
      ENV["FAKE_KITTY_LAUNCH_EXITS"] = "1"

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("/claude start: the window closed at once: check bundles.claude-peer.start_command (it runs as " \
               "`sh -l -c \"exec claude\"`, so it needs that login shell's PATH)")
      expect(mark).to be_nil
      expect(File.exist?(File.join(bundle.ctx.session_dir, "state.json"))).to be(false)
    end

    it "refuses on a session already paired, with the pairing's line, before anything is written" do
      kitty_running
      hook_added
      live = File.join(tmpdir, "live.sock")
      servers << UNIXServer.new(live)
      bundle.pair_peer("claude", address: live, from: "Claude Code in /w")

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("/claude pair: paired already, with Claude Code in /w; unpair first (/claude unpair, or the chip's Unpair)")
      expect(mark).to be_nil
      expect(launches).to eq([])
    end

    it "ends a pairing whose Claude is gone first (the closed tab's Start one in kitty), and says so" do
      kitty_running
      hook_added
      gone = File.join(tmpdir, "gone.sock")
      bundle.pair_peer("claude", address: gone, from: "Claude Code in /w")

      expect(bundle.command("/claude start", user_typed: true))
        .to start_with("the paired Claude Code session was gone (no inbox at #{gone}), so its pairing ended; opened a background tab")
      expect(link).to be_nil
      expect(mark).not_to be_nil
    end

    it "refuses without the start hook (a Claude started there couldn't pair on its own): no wait, no tab" do
      kitty_running

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("/claude start: install the start hook first (/claude install-skill)")
      expect(mark).to be_nil
      expect(launches).to eq([])
    end

    it "refuses with a start hook that points at a chi that is gone" do
      kitty_running
      settings = File.join(ENV.fetch("CLAUDE_CONFIG_DIR"), "settings.json")
      FileUtils.mkdir_p(File.dirname(settings))
      hook = { "type" => "command", "command" => "/gone/chi peer announce claude 2>/dev/null || true" }
      File.write(settings, JSON.generate("hooks" => { "SessionStart" => [{ "hooks" => [hook] }] }))

      expect(bundle.command("/claude start", user_typed: true)).to start_with("/claude start: the start hook points at a chi that is gone")
      expect(mark).to be_nil
    end
  end

  # peer-start-pane: the session's attached chi TUI marked its kitty window (TerminalUI::AttachLauncher#mark_window).
  describe "/claude start next to this session's chi terminal" do
    let(:tui_pid) { 4242 }

    # One kitty: the user's shell in the focused tab, this session's chi in a background tab of +layout+.
    def chi_terminal(layout: "fat", mark: "#{session.id}:#{tui_pid}")
      socket = File.join(sock_dir, "kitty-1")
      UNIXServer.new(socket).close unless File.socket?(socket)
      shell = { "id" => 2, "title" => "fish", "cwd" => tmpdir, "foreground_processes" => [{ "cmdline" => ["fish"], "pid" => 1 }] }
      chi = { "id" => 4, "title" => "chi", "cwd" => tmpdir, "user_vars" => { "chi_session" => mark },
              "foreground_processes" => [{ "cmdline" => %w[ruby chi], "pid" => tui_pid }] }
      File.write(File.join(ls_dir, "kitty-1.json"),
                 JSON.generate([{ "id" => 1, "is_focused" => true,
                                  "tabs" => [{ "layout" => "tall", "is_focused" => true, "windows" => [shell] },
                                             { "layout" => layout, "is_focused" => false, "windows" => [chi] }] }]))
    end

    def tab_of(window)
      JSON.parse(File.read(File.join(ls_dir, "kitty-1.json"))).first["tabs"]
          .find { |tab| tab["windows"].any? { |w| w["id"] == window } }["windows"].map { |w| w["id"] }
    end

    def split_argv(location) = ["launch", "--type=window", "--match", "window_id:4", "--next-to", "id:4",
                                "--location=#{location}", "--keep-focus", "--cwd", tmpdir, "/bin/sh", "-l", "-c", "exec claude"]

    def tab_argv = ["launch", "--type=tab", "--keep-focus", "--cwd", tmpdir, "--tab-title", "claude · chi #{id8}",
                    "/bin/sh", "-l", "-c", "exec claude"]

    before { hook_added }

    it "opens a pane in chi's own tab, next to it, keeping the focus where it is (fat: the layout's next slot)" do
      chi_terminal

      expect(bundle.command("/claude start", user_typed: true))
        .to eq("opened a pane next to this chi running `claude`: it pairs when it starts (waiting 10 min)")

      expect(launches).to eq([split_argv("neighbor")])
      expect(tab_of(5)).to eq([4, 5])
      expect(state["pane"]).to include("key" => "#{sock_dir}/kitty-1#5", "title" => "claude · chi #{id8}")
      expect(bundle.command("/claude start", user_typed: true)).to start_with("/claude start: already starting claude · chi #{id8} in kitty")
      expect(bundle.command("/claude show", user_typed: true)).to be_nil
      expect(calls.last).to eq(["focus-window", "--match", "id:5"])
    end

    it "splits in the splits layout" do
      chi_terminal(layout: "splits")

      bundle.command("/claude start", user_typed: true)

      expect(launches).to eq([split_argv("split")])
    end

    it "opens today's background tab with open_in: tab, chi's terminal or not" do
      chi_terminal
      tabbed = shipped_bundle("claude-peer", host: host, settings: { "open_in" => "tab" })

      expect(tabbed.command("/claude start", user_typed: true))
        .to eq("opened a background tab \"claude · chi #{id8}\" running `claude`: it pairs when it starts (waiting 10 min)")
      expect(launches).to eq([tab_argv])
    end

    it "takes another open_in value as pane, and says so" do
      chi_terminal
      odd = shipped_bundle("claude-peer", host: host, settings: { "open_in" => "tabs" })

      expect(odd.command("/claude start", user_typed: true))
        .to start_with("open_in \"tabs\" isn't pane or tab: opened a pane next to this chi running `claude`")
      expect(launches).to eq([split_argv("neighbor")])
    end

    it "opens a tab when chi's tab is in the stack layout (the pane would be hidden behind chi)" do
      chi_terminal(layout: "stack")

      expect(bundle.command("/claude start", user_typed: true))
        .to start_with("opened a background tab \"claude · chi #{id8}\" (#{Samagotchi::Plugin::Panes::STACKED})")
      expect(launches).to eq([tab_argv])
    end

    it "opens one tab when kitty refuses the pane (a kitty without --next-to, the window gone)" do
      chi_terminal
      ENV["FAKE_KITTY_SPLIT_FAILS"] = "1"

      expect(bundle.command("/claude start", user_typed: true))
        .to start_with("opened a background tab \"claude · chi #{id8}\" (#{Samagotchi::Plugin::Panes::SPLIT_FAILED})")
      expect(launches).to eq([split_argv("neighbor"), tab_argv])
    end

    it "opens no tab after a pane launch that timed out (it may still open), and leaves no wait" do
      chi_terminal
      ENV["FAKE_KITTY_LAUNCH_SLEEP"] = "5"
      # Past the fake kitty's Ruby start (it logs its argv first; a slow CI
      # runner takes over 0.3 s), well short of its 5 s launch sleep.
      stub_const("Samagotchi::Panes::LAUNCH_SECONDS", 1.5)

      expect(bundle.command("/claude start", user_typed: true)).to eq("/claude start: kitty didn't open the window")
      expect(launches).to eq([split_argv("neighbor")])
      expect(mark).to be_nil
    end

    it "never opens next to a stale mark (that TUI gone, a shell there now) or another session's chi" do
      chi_terminal(mark: "#{session.id}:9999")
      expect(bundle.command("/claude start", user_typed: true)).to start_with("opened a background tab \"claude · chi #{id8}\" #{no_terminal}")

      bundle.command("/claude unpair", user_typed: true)
      chi_terminal(mark: "0ther000-0000-4000-8000-000000000000:#{tui_pid}")
      expect(bundle.command("/claude start", user_typed: true)).to start_with("opened a background tab \"claude · chi #{id8}\" #{no_terminal}")
      expect(launches.map { |argv| argv.first(2) }).to all(eq(["launch", "--type=tab"]))
    end

    it "refuses an in: other than :pane or :tab (a string from a setting, say) before opening anything" do
      chi_terminal

      Samagotchi::UserTyped.as(true) do
        expect { bundle.ctx.panes.open(command: ["claude"], cwd: tmpdir, title: "t", in: "pane") }
          .to raise_error(ArgumentError, 'in: is :pane or :tab, not "pane"')
      end
      expect(launches).to be_empty
    end
  end

  describe "a model's tool call" do
    # A bundle whose tools try to open and paste: a tool call runs outside the user-typed seam.
    let(:dir) do
      File.join(tmpdir, "pane-tools").tap do |d|
        FileUtils.mkdir_p(d)
        File.write(File.join(d, "plugin.rb"), <<~RUBY)
          class Plugin
            def initialize(_settings); end

            def register(chi)
              chi.tool "open_pane", "Open a pane", params: {} do |_args, ctx|
                ctx.panes.open(command: ["claude"], cwd: "/", title: "t").to_h.to_s
              rescue Samagotchi::Plugin::Panes::NotTyped => e
                "refused: \#{e.message}"
              end
              chi.tool "paste_pane", "Paste into a pane", params: {} do |_args, ctx|
                ref = Samagotchi::Panes::PaneRef.new(driver: "kitty", key: "#{sock_dir}/kitty-1#4")
                ctx.panes.paste(ref, "rm -rf ~").to_s
              rescue Samagotchi::Plugin::Panes::NotTyped => e
                "refused: \#{e.message}"
              end
            end
          end
        RUBY
        sha = Digest::SHA256.file(File.join(d, "plugin.rb")).hexdigest
        File.write(File.join(d, "manifest.yml"), <<~YAML)
          name: pane-tools
          version: 1.0.0
          description: "spec: tools that try to open and paste a pane"
          files: {}
          plugin:
            file: plugin.rb
            sha256: sha256:#{sha}
          trust_level: reviewed
        YAML
      end
    end

    it "can't open a tab or paste into a window" do
      kitty_running
      tools = load_bundle(dir, host: host)

      expect(tools.tool("open_pane")).to eq("refused: it opens a kitty window on your screen, so it runs only when you tap it or type it")
      expect(tools.tool("paste_pane")).to eq("refused: it types into a window on your screen, so it runs only when you tap it or type it")
      expect(calls).to eq([])
    end
  end

  describe "the tab chi started" do
    before do
      kitty_running
      hook_added
      bundle.command("/claude start", user_typed: true)
    end

    it "is shown by /claude show alone, only when the user typed or tapped it" do
      expect(bundle.command("/claude show")).to eq("/claude show: Show brings a window to the front, so it runs only when " \
                                                   "you tap it or type it")
      expect(bundle.command("/claude show", user_typed: true)).to be_nil
      expect(calls.last).to eq(["focus-window", "--match", "id:5"])
    end

    it "makes /claude's card say Paired · started by chi, with Show and Unpair, while its tab is open (scene 5)" do
      claude_in_tab(5)

      bundle.command("/claude")

      card = bundle.cards.last
      expect(card[:rows]).to eq([{ title: "Paired · started by chi", sub: "claude · chi #{id8} · last heard just now" }])
      expect(card[:actions].first(2)).to eq([{ label: "Show", command: "/claude show", row: 0, primary: true },
                                             { label: "Unpair", command: "/claude unpair", row: 0 }])
    end

    it "has no started row, and Show refuses, for a Claude paired in another window" do
      claude_in_tab(4)

      bundle.command("/claude")

      expect(bundle.cards.last[:rows]).to be_nil
      expect(bundle.command("/claude show", user_typed: true)).to eq("/claude show: the paired Claude doesn't run in the window chi started")
      expect(calls.map(&:first)).not_to include("focus-window")
    end

    it "takes no ref on a socket kitty.listen_on doesn't name (a forged state.json): no tab, no kitty @ at it" do
      File.write(File.join(bundle.ctx.session_dir, "state.json"),
                 JSON.generate("pane" => { "driver" => "kitty", "key" => "#{tmpdir}/evil#5", "title" => "x", "at" => Time.now.utc.iso8601 }))

      expect(bundle.command("/claude show", user_typed: true)).to eq("/claude show: its kitty window is closed (/claude start opens another)")
      sockets = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line)["argv"][2] } : []
      expect(sockets).not_to include("unix:#{tmpdir}/evil")
    end

    it "says its tab is closed, with Start one in kitty, once that Claude ended (scene 5, phone)" do
      claude_in_tab(5)
      servers.each(&:close)
      File.delete(File.join(tmpdir, "c.sock"))
      canned = JSON.parse(File.read(File.join(ls_dir, "kitty-1.json")))
      canned.first["tabs"].pop
      File.write(File.join(ls_dir, "kitty-1.json"), JSON.generate(canned))

      bundle.command("/claude")

      card = bundle.cards.last
      expect(card[:rows]).to eq([{ title: "Its kitty window is closed",
                                   sub: "That Claude ended. Start another, or wait for one you start yourself." }])
      expect(card[:actions].first(2)).to eq([{ label: "Start one in kitty", command: "/claude start", row: 0, primary: true },
                                             { label: "Unpair", command: "/claude unpair", row: 0 }])
      expect(bundle.command("/claude show", user_typed: true)).to eq("/claude show: its kitty window is closed (/claude start opens another)")
      expect(card[:title]).to eq("claude-peer: ended")
    end
  end

  describe "/codex start" do
    it "opens Codex with the first prompt \"pair with chi\" (one Codex turn), with no start hook to need" do
      kitty_running

      expect(codex.command("/codex start", user_typed: true))
        .to eq("opened a background tab \"codex · chi #{id8}\" #{no_terminal} running `codex` with the first prompt \"pair with " \
               "chi\" (one Codex turn): it pairs when Codex runs it (waiting 10 min)")
      expect(mark("codex")).to have_attributes(session: session.id, app: "Codex")
      expect(launches.last.last(4)).to eq(["/bin/sh", "-l", "-c", "exec codex pair\\ with\\ chi"])
    end

    it "/codex pair (a peer that doesn't list itself) waits, its mark naming the app for chi web's waiting chip" do
      expect(codex.command("/codex pair", user_typed: true)).to start_with("waiting for a Codex session (10 min)")
      expect(mark("codex")).to have_attributes(session: session.id, app: "Codex")
    end

    it "works with the start hook stale or current (its first prompt pairs either way); only a current one adds the " \
       "review hint" do
      kitty_running
      opened = "opened a background tab \"codex · chi #{id8}\" #{no_terminal} running `codex` with the first prompt \"pair with " \
               "chi\" (one Codex turn): it pairs when Codex runs it (waiting 10 min)"
      FileUtils.mkdir_p(codex_home)
      File.write(File.join(codex_home, "hooks.json"),
                 JSON.generate("hooks" => { "SessionStart" => [{ "hooks" => [{ "type" => "command",
                                                                               "command" => "/gone/bin/chi peer announce codex" }] }] }))

      expect(codex.command("/codex start", user_typed: true)).to eq(opened)
      codex.command("/codex unpair", user_typed: true)

      codex.command("/codex install-hook --yes", user_typed: true)
      expect(codex.command("/codex start", user_typed: true))
        .to eq("#{opened}; if Codex shows Hooks need review, Show its window and answer it")
      expect(mark("codex")).not_to be_nil
      expect(launches.size).to eq(2)
    end

    it "is refused from a chi send-run command, and with kitty not running leaves no wait" do
      expect(codex.command("/codex start")).to start_with("/codex start: it opens a kitty window on your screen")
      expect(codex.command("/codex start", user_typed: true)).to eq("/codex start: kitty isn't running or `kitty.listen_on` isn't set")
      expect(mark("codex")).to be_nil
    end

    it "is offered on the unpaired status card, saying the turn it spends" do
      codex.command("/codex")

      expect(codex.cards.last[:actions]).to include(label: "Start one in kitty (one Codex turn)", command: "/codex start")
    end
  end
end
