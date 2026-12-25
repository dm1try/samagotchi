# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "socket"
require "samagotchi/testing/rspec"
require "samagotchi/panes"
require "samagotchi/plugin/peer"
require "samagotchi/plugin/peer_start"

# ctx.panes in a loaded bundle, on spec/fixtures/desktop/fake_kitty: a tool call can't open or paste, and a pane
# whose launch timed out isn't followed by a tab. Panes itself is spec/panes_spec.rb; /<peer> start with a real peer
# bundle is lib/samagotchi/bundles/claude-peer/spec/start_spec.rb.
RSpec.describe "ctx.panes", :bundle do
  let(:tmpdir) { File.realpath(Dir.mktmpdir("cs", "/tmp")) }
  let(:host) { { session_id: sandbox.save_session(cwd: tmpdir), cwd: tmpdir } }
  let(:sock_dir) { File.join(tmpdir, "k").tap { |d| FileUtils.mkdir_p(d) } }
  let(:log) { File.join(tmpdir, "kitty.log") }
  let(:fake_kitty) { File.expand_path("../../fixtures/desktop/fake_kitty", __dir__) }
  let(:tui_pid) { 4242 }

  before do
    sandbox.config("kitty" => { "listen_on" => "unix:#{sock_dir}/kitty", "binary" => fake_kitty })
    ENV.update("FAKE_KITTY_LS" => tmpdir, "FAKE_KITTY_LOG" => log, "SHELL" => "/bin/sh")
    Samagotchi::Plugin::PeerStart.settle_seconds = 0
    # One kitty: this session's chi terminal, alone in window 4.
    UNIXServer.new(File.join(sock_dir, "kitty-1")).close
    chi = { "id" => 4, "title" => "chi", "cwd" => tmpdir, "user_vars" => { "chi_session" => "#{host[:session_id]}:#{tui_pid}" },
            "foreground_processes" => [{ "cmdline" => %w[ruby chi], "pid" => tui_pid }] }
    File.write(File.join(tmpdir, "kitty-1.json"),
               JSON.generate([{ "id" => 1, "is_focused" => true, "tabs" => [{ "layout" => "fat", "windows" => [chi] }] }]))
  end

  after do
    Samagotchi::Plugin::PeerStart.settle_seconds = nil
    FileUtils.rm_rf(tmpdir)
  end

  def calls = File.exist?(log) ? File.readlines(log).map { |line| JSON.parse(line)["argv"].drop(3) } : []

  def load_plugin(name, source, **)
    dir = File.join(tmpdir, name).tap { |path| FileUtils.mkdir_p(path) }
    File.write(File.join(dir, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(dir, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    load_bundle(dir, host: host, **)
  end

  it "can't open a tab or paste into a window from a model's tool call" do
    tools = load_plugin("pane-tools", <<~RUBY)
      class Plugin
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

    expect(tools.tool("open_pane")).to eq("refused: it opens a kitty window on your screen, so it runs only when you tap it or type it")
    expect(tools.tool("paste_pane")).to eq("refused: it types into a window on your screen, so it runs only when you tap it or type it")
    expect(calls).to eq([])
  end

  it "refuses an in: other than :pane or :tab (a string from a setting, say) before opening anything" do
    panes = load_plugin("bare", "class Plugin; def register(_chi); end; end").ctx.panes

    Samagotchi::UserTyped.as(true) do
      expect { panes.open(command: ["claude"], cwd: tmpdir, title: "t", in: "pane") }
        .to raise_error(ArgumentError, 'in: is :pane or :tab, not "pane"')
    end
    expect(calls).to eq([])
  end

  it "opens no tab after a /<peer> start's pane launch that timed out (it may still open), and leaves no wait" do
    peer = load_plugin("tess-peer", <<~RUBY)
      class Plugin < Samagotchi::Plugin::Peer
        PEER = "tess"
        BUNDLE = "tess-peer"
        NAME = "Tess"
        APP = "Tess Code"
        COMMAND = "/tess"
        TOOL = "tess_send"
        READ_TOOL = "tess_read"
        TOOL_DESCRIPTION = "Send to Tess."
        TOOL_PARAMS = {}.freeze
        USAGE = "usage: /tess"
        STATUS_CARD = "tess"
        SKILL_CARD = "tess-skill"
      end
    RUBY
    ENV["FAKE_KITTY_LAUNCH_SLEEP"] = "5"
    # Past the fake kitty's Ruby start (it logs its argv first; a slow CI
    # runner takes over 0.3 s), well short of its 5 s launch sleep.
    stub_const("Samagotchi::Panes::LAUNCH_SECONDS", 1.5)

    expect(peer.command("/tess start", user_typed: true)).to eq("/tess start: kitty didn't open the window")
    expect(calls.select { |argv| argv.first == "launch" })
      .to eq([["launch", "--type=window", "--match", "window_id:4", "--next-to", "id:4", "--location=neighbor", "--keep-focus",
               "--cwd", tmpdir, "/bin/sh", "-l", "-c", "exec tess"]])
    expect(peer.ctx.peers.waiting("tess")).to be_nil
  end
end
