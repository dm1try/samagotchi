# frozen_string_literal: true

require "tmpdir"
require "open3"
require "json"
require "samagotchi/testing/rspec"

RSpec.describe "The vibe-peer plugin", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:tmpdir) { File.realpath(Dir.mktmpdir("vibe-peer")) }
  let(:state_dir) { File.join(File.dirname(sandbox.state_dir), "samagotchi", "sessions") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:bundle) { load_bundle(bundle_dir, host: { session_id: session.id, cwd: tmpdir, state_dir: state_dir }) }
  let(:address) { "019a1b2c-3d4e-7f80-9abc-def012345678" }

  before { ENV["VIBE_HOME"] = File.join(tmpdir, "vibe-home") }
  after { FileUtils.rm_rf(tmpdir) }

  it "keeps sends inline in the outbox and says they wait" do
    bundle.pair_peer("vibe", address: address)
    text = "a" * 5000
    result = bundle.tool("vibe_send", kind: "validate", title: "check", text: text)

    expect(bundle.tools["vibe_send"].label).to eq("for Vibe")
    expect(result).to include("waiting for Vibe", "next message", "running turn ends")
    expect(result).not_to include("sent")
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to include(address, "waiting", "check")
    expect(bundle.cards.last[:body]).not_to include("chars, inline")
  end

  it "says when Vibe receives each typed send, including the last answer" do
    bundle.pair_peer("vibe", address: address)
    %w[validate context].each do |kind|
      expect(bundle.command("/vibe #{kind} hello"))
        .to include("waiting for Vibe: #{kind} · hello", "with your next message there, or when its running turn ends (a validate or a question)")
    end
    bundle.fire(:after_turn, status: "completed", messages: [{ role: "model", content: "The answer" }])
    expect(bundle.command("/vibe last"))
      .to include("waiting for Vibe: context", "with your next message there, or when its running turn ends (a validate or a question)")
  end

  it "refuses an invalid Vibe session id and does not offer a start action" do
    bundle.pair_peer("vibe", address: "/tmp/example")
    expect(bundle.tool("vibe_send", kind: "question", title: "q", text: "why?")).to include("isn't a Vibe session id")
    bundle.command("/vibe")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).not_to include("/vibe start")
  end

  it "shows status before a session has been saved" do
    no_session = load_bundle(bundle_dir, host: { session_id: nil, cwd: tmpdir, state_dir: state_dir })
    expect(no_session.command("/vibe")).to be_nil
    expect(no_session.cards.last[:body]).to include("not paired")
  end

  it "offers installation until all three plugin files are current" do
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to include("install the chi-peer skill")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).to include("/vibe install-skill")

    bundle.command("/vibe install-skill --yes", user_typed: true)
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).not_to include("install the chi-peer skill")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).not_to include("/vibe install-skill")
    expect(bundle.cards.last[:body]).to include('tell Vibe "pair with chi"')

    bundle.pair_peer("vibe", address: address)
    bundle.command("/vibe")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).not_to include("/vibe install-skill")
    hooks = File.join(ENV.fetch("VIBE_HOME"), "plugins", "chi-peer", "ai.mistral.vibe", "hooks.toml")
    File.write(hooks, "edited")
    bundle.command("/vibe")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).to include("/vibe install-skill")
    FileUtils.rm_f(hooks)
    bundle.command("/vibe")
    expect(bundle.cards.last[:actions].map { |action| action[:command] }).to include("/vibe install-skill")
  end

  it "warns on status and install cards until the chi launcher is executable" do
    launcher = File.join(tmpdir, "chi")
    allow(Samagotchi::ChiShim).to receive(:path).and_return(launcher)
    warning = "chi's launcher `#{launcher}` is missing or not executable"
    ["/vibe", "/vibe install-skill", "/vibe install-skill --yes"].each do |command|
      bundle.command(command, user_typed: true)
      expect(bundle.cards.last[:body]).to include(warning, "chi sessions restart")
    end

    File.write(launcher, "#!/bin/sh\n")
    File.chmod(0o644, launcher)
    bundle.pair_peer("vibe", address: address)
    ["/vibe", "/vibe install-skill"].each do |command|
      bundle.command(command, user_typed: true)
      expect(bundle.cards.last[:body]).to include(warning)
    end
    File.chmod(0o755, launcher)
    ["/vibe", "/vibe install-skill", "/vibe install-skill --yes"].each do |command|
      bundle.command(command, user_typed: true)
      expect(bundle.cards.last[:body]).not_to include(warning)
    end
  end

  it "shows waiting, offered and handed over messages and clears them on unpair" do
    bundle.pair_peer("vibe", address: address)
    bundle.tool("vibe_send", kind: "question", title: "what?", text: "question")
    rows = Samagotchi::PeerOutbox.list(session.id, "vibe", state_dir: state_dir)
    Samagotchi::PeerOutbox.offer(session.id, "vibe", rows, turn_id: "turn", via: "start",
                                                           address: address, state_dir: state_dir)
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to include("offered · question · what?")
    Samagotchi::PeerOutbox.confirm(session.id, "vibe", turn_id: "turn", address: address, state_dir: state_dir)
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to match(/handed over \d\d:\d\d · question · what\?/)
    bundle.command("/vibe unpair")
    expect(Samagotchi::PeerOutbox.list(session.id, "vibe", state_dir: state_dir)).to be_empty
  end

  it "limits status history to the latest ten rows" do
    bundle.pair_peer("vibe", address: address)
    12.times do |index|
      bundle.tool("vibe_send", kind: "question", title: "item #{index + 1}", text: "question")
      message = Samagotchi::PeerOutbox.list(session.id, "vibe", state_dir: state_dir).last
      Samagotchi::PeerOutbox.offer(session.id, "vibe", [message], turn_id: "turn-#{index}", via: "start",
                                                                     address: address, state_dir: state_dir)
      Samagotchi::PeerOutbox.confirm(session.id, "vibe", turn_id: "turn-#{index}", address: address,
                                                                   state_dir: state_dir)
    end

    bundle.command("/vibe")
    body = bundle.cards.last[:body]
    expect(body).to include("… 2 older")
    expect(body).not_to match(/question · item [12] ·/)
    expect(body).to include("question · item 3 ·", "question · item 12 ·")
  end

  it "reports a full outbox instead of claiming the send succeeded" do
    bundle.pair_peer("vibe", address: address)
    20.times { |i| bundle.tool("vibe_send", kind: "context", title: "item #{i}", text: "x") }
    expect(bundle.tool("vibe_send", kind: "context", title: "overflow", text: "x"))
      .to eq("Error: wait for Vibe or /vibe unpair")
  end

  it "previews and installs only on a user's command, with working hook gates" do
    home = File.join(tmpdir, "vibe home")
    ENV["VIBE_HOME"] = home
    root = File.join(home, "plugins", "chi-peer")
    bundle.command("/vibe install-skill", user_typed: true)
    expect(bundle.cards.last[:body]).to include("plugin.json", "hooks.toml", "SKILL.md")
    expect(bundle.cards.last[:body]).to include("vibe --resume <id>", "[tools.bash]", "allowlist_extra",
                                                "peer say", "peer pair", "asks for your OK each time it runs chi",
                                                "never edits")
    expect(File.exist?(root)).to be(false)
    expect(bundle.command("/vibe install-skill --yes")).to include("only when you")
    expect(File.exist?(root)).to be(false)

    expect(bundle.command("/vibe install-skill --yes", user_typed: true)).to be_nil
    manifest = JSON.parse(File.read(File.join(root, "plugin.json")))
    expect(manifest.dig("extensions", "ai.mistral.vibe", "schemaVersion")).to eq(1)
    hooks = File.join(root, "ai.mistral.vibe", "hooks.toml")
    python = %w[python3.14 python3.13 python3.12 python3.11].find do |name|
      ENV.fetch("PATH").split(File::PATH_SEPARATOR).any? { |dir| File.executable?(File.join(dir, name)) }
    end
    skip "Python 3.11+ is needed to parse TOML" unless python
    parsed, err, status = Open3.capture3(python, "-c", "import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],'rb'))))", hooks)
    expect(status.success?).to be(true), err
    entries = JSON.parse(parsed).fetch("hooks")
    expect(entries.map { |entry| [entry["name"], entry["type"], entry["match"], entry["timeout"]] })
      .to eq([["mail", "pre_agent", "main", 10], ["llm", "pre_llm", "main", 10], ["end", "post_agent", "main", 10]])
    expect(entries).not_to include(include("strict"))
    skill = File.read(File.join(root, "skills", "chi-peer", "SKILL.md"))
    expect(skill).not_to include("__CHI_")
    expect(skill).to include("chi-peer: this Vibe session's id is", "peer pair vibe --here",
                             "--peer-session", "peer say vibe", "--wake", "--nowake", "--re", "-m",
                             "quit Vibe and run `vibe --resume <id>`", "not the user's")
    expect(skill).not_to include("< answer")

    log = File.join(tmpdir, "chi.log")
    fake = sandbox.fake_executable("chi", "cat > '#{log}'\nprintf '{\"ok\":true}'\n")
    allow(Samagotchi::ChiShim).to receive(:path).and_return(fake)
    bundle.command("/vibe install-skill --yes", user_typed: true)
    parsed, = Open3.capture2(python, "-c", "import json,sys,tomllib; print(json.dumps(tomllib.load(open(sys.argv[1],'rb'))))", hooks)
    entries = JSON.parse(parsed).fetch("hooks")
    payload = { session_id: address, prompt: "pair with chi" }.to_json
    output, _, run = Open3.capture3("/bin/sh", "-c", entries.first.fetch("command"), stdin_data: payload)
    expect(run.success?).to be(true)
    expect(output).to eq('{"ok":true}')
    expect(File.read(log)).to eq(payload)
    quoted = { session_id: address, prompt: 'say "hi", then pair with chi' }.to_json
    output, _, run = Open3.capture3("/bin/sh", "-c", entries.first.fetch("command"), stdin_data: quoted)
    expect(run.success?).to be(true)
    expect(output).to eq('{"ok":true}')
    FileUtils.rm_f(log)
    entries.drop(1).each do |entry|
      output, _, run = Open3.capture3("/bin/sh", "-c", entry.fetch("command"), stdin_data: payload)
      expect(run.success?).to be(true)
      expect(output).to eq("")
      expect(File.exist?(log)).to be(false)
    end
    flags = File.join(File.dirname(state_dir), "peer_outbox", "vibe")
    %w[waiting offered ended].each do |state|
      dir = File.join(flags, state, address)
      FileUtils.mkdir_p(dir)
      entries.each do |entry|
        output, _, run = Open3.capture3("/bin/sh", "-c", entry.fetch("command"),
                                        stdin_data: { session_id: address, prompt: "hello" }.to_json)
        expected = if (state == "waiting" && entry["name"] == "llm") || (state == "ended" && entry["name"] != "end")
                     ""
                   else
                     '{"ok":true}'
                   end
        expect(run.success?).to be(true)
        expect(output).to eq(expected)
      end
      FileUtils.rmdir(dir)
    end
    entries.each do |entry|
      output, _, run = Open3.capture3("/bin/sh", "-c", entry.fetch("command"),
                                      stdin_data: { session_id: "../bad", prompt: "pair with chi" }.to_json)
      expect(run.success?).to be(true)
      expect(output).to eq("")
    end
    File.write(hooks, "edited")
    bundle.command("/vibe")
    expect(bundle.cards.last[:body]).to include("skill: **differs")
    bundle.command("/vibe install-skill")
    expect(bundle.cards.last[:body]).to include("```diff", "-edited")
  ensure
    ENV.delete("VIBE_HOME")
  end
end
