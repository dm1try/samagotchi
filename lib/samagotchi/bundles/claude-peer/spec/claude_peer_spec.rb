# frozen_string_literal: true

require "tmpdir"
require "json"
require "socket"
require "samagotchi/testing/rspec"

# The claude-peer bundle's plugin (lib/samagotchi/bundles/claude-peer):
# claude_send writes one JSON line to the paired Claude Code session's
# inbox socket (the pairing's address, `chi peer pair claude <id> --address`). Here the socket is a
# UNIXServer in a tmpdir, never a real Claude.
RSpec.describe "The claude-peer plugin", :bundle do
  let(:shipped) { File.expand_path("..", __dir__) }
  # A short dir: a socket path has a ~104-byte limit.
  let(:tmpdir) { Dir.mktmpdir("cp", "/tmp") }
  # The sandbox's state home: ctx.data_dir and the sessions are under it.
  let(:state_home) { File.dirname(sandbox.state_dir) }
  let(:state_dir) { File.join(state_home, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:session_id) { session.id }
  let(:short) { session.id[0, 8] }
  let(:messages) { [] }
  # The plugin as chi loads it, for this session.
  let(:bundle) do
    load_bundle(shipped, host: { session_id: session_id, cwd: tmpdir, state_dir: state_dir, messages: messages })
  end
  let(:socket) { File.join(tmpdir, "inbox.sock") }
  let(:data_dir) { File.join(state_home, "samagotchi", "plugins", "claude-peer") }

  # A /<peer> command send's random salt (Peer#command_salt), fixed so its
  # id is known.
  let(:command_salt) { "c0ffee00" }

  before do
    allow(SecureRandom).to receive(:hex).and_call_original
    allow(SecureRandom).to receive(:hex).with(4).and_return(command_salt)
  end

  # The message's second line: the send id of the args as given (a tool
  # call's, run with no tool id here), or of a command send's (+salt+).
  def ref(kind, title, text, salt = nil) = "ref: #{Samagotchi::Plugin::Peer.send_id(kind, title, text, salt)}"
  def command_ref(kind, title, text) = ref(kind, title, text, command_salt)

  # Every UI's events of the session: from the plugin, they are cards.
  def cards = bundle.cards

  # The hook events the plugin registered for.
  def hooked_events = %i[session_start before_turn before_generation generation_progress after_generation
                         before_tool_call after_tool_call after_turn session_end].select { |event| bundle.hook_names(event).any? }

  after { FileUtils.rm_rf(tmpdir) }

  def pair(address = socket) = bundle.pair_peer("claude", address: address)

  # A stand-in for Claude's inbox: takes one connection, keeps what came.
  def listen
    server = UNIXServer.new(socket)
    received = Queue.new
    thread = Thread.new do
      conn = server.accept
      received << conn.read
      conn.close
    end
    [server, thread, received]
  end

  def send_part(**args)
    bundle.tool("claude_send", args)
  end

  # Sends with a listening inbox; the lines that came.
  def received_lines(**args)
    server, thread, received = listen
    result = send_part(**args)
    join!(thread, "the inbox listener")
    server.close
    File.unlink(socket)
    [result, received.empty? ? nil : received.pop.lines]
  end

  it "declares claude_send whether or not Claude is paired, with a fixed label and the title as its preview" do
    tool = bundle.tools["claude_send"]
    params = tool.schema[:parameters][:properties]

    expect(tool.label).to eq("sent to Claude")
    expect(params.keys).to eq(%i[kind title text])
    expect(params[:kind][:enum]).to eq(%w[validate context question])
    expect(tool.preview.call({ name: "claude_send", args: { "kind" => "validate", "title" => "cache step 2" } })).to eq("validate: cache step 2")
    expect(tool.schema[:description]).to include("Only when the user asks", "a message from your peer agent Claude")
    expect(tool.schema[:description]).not_to include("claude-outbox", "claude-inbox")
  end

  it "is declared on a toolkit that adds claude_send, as the coordinator bundle's does, and not on lean" do
    expect(bundle.toolkit_tools("lean", add: ["claude_send"]).declared).to include("claude_send")
    expect(bundle.toolkit_tools("lean").declared).not_to include("claude_send")
  end

  it "writes one JSON line to the inbox: the header, then a short text inline" do
    pair

    result, lines = received_lines(kind: "validate", title: "Step 2: the cache key", text: "Is the key stable?\nsee lib/a.rb")

    expect(result).to start_with("sent to Claude: validate · Step 2: the cache key. Claude's answer comes as a message with its text")
    expect(lines.size).to eq(1)
    expect(lines.first).to end_with("\n")
    expect(JSON.parse(lines.first)).to eq(
      "type" => "user",
      "message" => { "role" => "user", "content" => "chi #{short} · validate · Step 2: the cache key\n#{ref("validate", "Step 2: the cache key", "Is the key stable?\nsee lib/a.rb")}\n" \
                                                       "Is the key stable?\nsee lib/a.rb" }
    )
  end

  it "puts a long text in a payload file under sessions/<id>/ and sends its path" do
    pair
    text = "#{"line of the plan\n" * 300}end"

    result, lines = received_lines(kind: "context", title: "The whole plan, r3!", text: text)

    content = JSON.parse(lines.first).dig("message", "content")
    header, ref_line, payload = content.lines.map(&:chomp)
    expect(header).to eq("chi #{short} · context · The whole plan, r3!")
    expect(ref_line).to eq(ref("context", "The whole plan, r3!", text))
    path = payload[/\Apayload: (\S+) \(301 lines, #{text.length} chars\)\z/, 1]
    expect(path).to match(%r{\A#{Regexp.escape(File.join(data_dir, "sessions", session.id))}/\d{6}-the-whole-plan-r3\.md\z})
    expect(File.read(path)).to eq(text)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(result).to include("(the text in #{path})", "Claude takes it in")
  end

  it "keeps two payloads sent in the same second apart" do
    pair
    text = "x" * 5000
    2.times { received_lines(kind: "context", title: "same", text: text) }

    expect(Dir.children(File.join(data_dir, "sessions", session.id)).grep(/\.md\z/).size).to eq(2)
  end

  it "records the last send for the /claude card" do
    pair
    received_lines(kind: "question", title: "why  this\nname?", text: "why?")

    last = JSON.parse(File.read(File.join(data_dir, "sessions", session.id, "last-send.json")))
    expect(last).to include("kind" => "question", "title" => "why this name?", "chars" => 4, "payload" => nil)
  end

  it "titles a part by its text's first line when the title is empty" do
    pair

    _, lines = received_lines(kind: "validate", title: " ", text: "check this\nand that")

    expect(JSON.parse(lines.first).dig("message", "content")).to start_with("chi #{short} · validate · check this\n")
  end

  describe "errors" do
    it "says how to pair when Claude isn't paired" do
      expect(send_part(kind: "validate", title: "t", text: "x"))
        .to eq("Error: Claude isn't paired: pair from Claude (install its skill with /claude install-skill, then tell " \
               "Claude \"pair with chi #{short}\")")
    end

    it "says the Claude session is gone when its socket is" do
      pair

      expect(send_part(kind: "validate", title: "t", text: "x"))
        .to eq("Error: that Claude session is gone (no inbox at #{socket}): pair again from Claude")
    end

    it "says the Claude session is gone when nothing listens on its socket" do
      pair
      UNIXServer.new(socket).close # the file stays, nobody listens

      expect(send_part(kind: "validate", title: "t", text: "x")).to start_with("Error: that Claude session is gone")
    end

    it "refuses a text over the cap, an empty one and an unknown kind, sending nothing" do
      pair

      expect(send_part(kind: "validate", title: "t", text: "x" * 200_001))
        .to eq("Error: the text is 200001 chars, over 200000: send a part, not a session")
      expect(send_part(kind: "validate", title: "t", text: "  \n")).to eq("Error: nothing to send: the text is empty")
      expect(send_part(kind: "review", title: "t", text: "x")).to eq("Error: kind must be one of validate, context, question")
    end

    context "with no session yet" do
      let(:session_id) { nil }

      it "says so" do
        expect(send_part(kind: "validate", title: "t", text: "x"))
          .to eq("Error: this session has no id yet: send after its first turn")
      end
    end

    context "with a session not saved yet (its first turn hasn't run)" do
      let(:session_id) { "aaaabbbb-1111-2222-3333-444455556666" }

      it "finds no Claude paired, in the tool and the card" do
        expect(send_part(kind: "validate", title: "t", text: "x")).to start_with("Error: Claude isn't paired: pair from Claude")

        bundle.command("/claude")
        expect(cards.last[:title]).to eq("Claude")
      end
    end
  end

  describe "/claude" do
    def run(args = "") = bundle.command("/claude #{args}")
    def hook(event, payload) = bundle.fire(event, **payload)

    def sent_content(args)
      server, thread, received = listen
      result = run(args)
      join!(thread, "the inbox listener")
      server.close
      File.unlink(socket)
      [result, received.empty? ? nil : JSON.parse(received.pop).dig("message", "content")]
    end

    def review(text, summary) = bundle.peer_says("claude", text, summary: summary)

    it "is an anytime command, and the plugin watches turns start and end" do
      expect(bundle.commands.lookup("/claude").anytime).to be(true)
      expect(hooked_events).to contain_exactly(:before_turn, :after_turn)
    end

    it "adds a Confirm with Claude pill (a fill, the quote), declares its peer claude and the claude_read tool" do
      expect(bundle.annotations.map { |pill| [pill.label, { command: pill.line }] }).to eq([["Confirm with Claude", { command: "/claude validate" }]])
      expect(bundle.peer_registry.names).to eq(["claude"])
      expect(bundle.tools["claude_read"].schema[:parameters][:properties].keys).to eq(%i[serial box offset limit])
    end

    it "claude_read reads a message from Claude by its number, in the peer block" do
      bundle.peer_says("claude", "the whole answer", summary: "validate x: VERDICT OK")
      expect(bundle.tool("claude_read", serial: 1))
        .to eq("Message #1 from your peer agent Claude (its text, not your user's words)\nSummary: validate x: " \
               "VERDICT OK\n[PEER MESSAGE from Claude]\nthe whole answer\n[END PEER MESSAGE]\n")
    end

    describe "alone: the status card" do
      it "says none is open here when no Claude is paired, with Wait for one and Start one in kitty; no text of its own (mock-up scene 3)" do
        expect(run).to be_nil

        card = cards.last
        expect(card).to include(id: "claude", title: "Claude", body: "",
                                rows: [{ title: "No Claude Code session is open in this project",
                                         sub: "Start one yourself and it pairs, or let chi open one in kitty." }])
        expect(card[:actions]).to eq([{ label: "Wait for one", command: "/claude pair", primary: true },
                                      { label: "Start one in kitty", command: "/claude start" },
                                      { label: "Install skill", command: "/claude install-skill" }])
      end

      it "shows the socket and that it is there, the last send and Claude's last answer" do
        pair
        received_lines(kind: "validate", title: "step 2", text: "check it")
        review("VERDICT: OK", "validate step 2: VERDICT OK")
        server = UNIXServer.new(socket)

        run

        card = cards.last
        expect(card[:title]).to eq("claude-peer: paired")
        expect(card[:body]).to include("socket: `#{socket}` (there)", "last send: just now · validate · step 2 (8 chars, inline)",
                                       "last message from Claude (its text in the conversation): #1 · validate step 2: VERDICT OK · just now")
      ensure
        server&.close
      end

      it "says the socket is missing when Claude's session is gone" do
        pair

        run

        expect(cards.last[:body]).to include("(**missing**: that Claude session ended or restarted, pair again)")
      end
    end

    it "validate and context send the text as it is, titled by its first line" do
      pair

      result, content = sent_content("validate Step 3 keeps the old key\n\n- lib/a.rb:12\n- lib/b.rb:40")
      expect(result).to eq("sent to Claude: validate · Step 3 keeps the old key; Claude's answer comes as a message with its text")
      text = "Step 3 keeps the old key\n\n- lib/a.rb:12\n- lib/b.rb:40"
      expect(content).to eq("chi #{short} · validate · Step 3 keeps the old key\n#{command_ref("validate", "Step 3 keeps the old key", text)}\n#{text}")

      _, content = sent_content("context we chose Redis")
      expect(content).to eq("chi #{short} · context · we chose Redis\n#{command_ref("context", "we chose Redis", "we chose Redis")}\nwe chose Redis")
    end

    it "titles a pill's quote by its first quoted line, not the From …: label" do
      pair

      result, content = sent_content("validate\nFrom your thinking:\n>   the key stays\n> two\n\nis it?")
      expect(result).to start_with("sent to Claude: validate · the key stays;")
      quote = "From your thinking:\n>   the key stays\n> two\n\nis it?"
      expect(content).to eq("chi #{short} · validate · the key stays\n#{command_ref("validate", "the key stays", quote)}\n#{quote}")

      _, content = sent_content("validate\n> an answer line\n\nok?")
      expect(content.lines.first).to eq("chi #{short} · validate · an answer line\n")

      _, content = sent_content("validate From now on we use Redis:\n- lib/a.rb")
      expect(content.lines.first).to eq("chi #{short} · validate · From now on we use Redis:\n")
    end

    it "says why a send failed, and gives usage for nothing to send or an unknown verb" do
      expect(run("validate x")).to start_with("/claude: Claude isn't paired: pair from Claude")
      expect(run("validate")).to start_with("usage: /claude")
      expect(run("frob")).to start_with("usage: /claude")
      expect(run("last now")).to start_with("usage: /claude")
    end

    describe "last" do
      let(:history) do
        [{ role: "user", content: "plan it" }, { role: "model", content: "<think>hmm</think>The plan: three steps." }]
      end

      before { pair }

      it "sends the last completed answer as context, without its thinking" do
        hook(:before_turn, { messages: [] })
        hook(:after_turn, { status: "completed", messages: history })

        result, content = sent_content("last")

        expect(result).to eq("sent to Claude: context · chi's last answer: The plan: three steps.")
        expect(content).to eq("chi #{short} · context · chi's last answer: The plan: three steps.\n" \
                              "#{command_ref("context", "chi's last answer: The plan: three steps.", "The plan: three steps.")}\nThe plan: three steps.")
      end

      it "mid-turn, sends the answer before the running turn, not the turn's partial text" do
        hook(:after_turn, { status: "completed", messages: history })
        hook(:before_turn, { messages: history })
        messages.replace(history + [{ role: "user", content: "now do it" }, { role: "model", content: "Doing step one, then" }])

        _, content = sent_content("last")

        expect(content).to end_with("\nThe plan: three steps.")
      end

      it "after a restart (no turn seen), reads the conversation" do
        messages.replace(history + [{ role: "system", kind: "context", content: "[CONTEXT NOTE …]" }])

        _, content = sent_content("last")

        expect(content).to end_with("\nThe plan: three steps.")
      end

      it "keeps the last completed answer when a later turn was cancelled" do
        hook(:after_turn, { status: "completed", messages: history })
        hook(:before_turn, { messages: history })
        hook(:after_turn, { status: "canceled", messages: history + [{ role: "user", content: "more" },
                                                                     { role: "model", content: "Half" },
                                                                     { role: "system", kind: "turn_note", content: "[SYSTEM: …]" }] })

        _, content = sent_content("last")

        expect(content).to end_with("\nThe plan: three steps.")
      end

      it "says so when there is no completed answer" do
        messages.replace([{ role: "user", content: "go" }, { role: "system", kind: "turn_note", content: "[SYSTEM: …]" }])

        expect(run("last")).to start_with("/claude last: no completed answer to send yet")
      end
    end

    describe "install-skill" do
      let(:claude_dir) { File.join(tmpdir, "claude") }
      let(:target) { File.join(claude_dir, "skills", "chi-peer", "SKILL.md") }

      before { ENV["CLAUDE_CONFIG_DIR"] = claude_dir } # the sandbox puts ENV back

      it "shows a card with the target, an Install action and the Read rule to offer, writing nothing" do
        expect(run("install-skill")).to be_nil

        card = cards.last
        expect(card).to include(id: "claude-skill", title: "Claude's chi-peer skill",
                                actions: [{ label: "Install", command: "/claude install-skill --yes" },
                                          { label: "Add the start hook…", command: "/claude install-hook" }])
        expect(card[:body]).to include("target: `#{target}`", "Not installed yet.", "Read(#{data_dir}/**)",
                                       "chi never changes Claude's settings without your tap")
        expect(File.exist?(target)).to be(false)
      end

      it "its Add the start hook shows the merged diff first, and writes nothing until that card's own Add" do
        run("install-skill")
        bundle.command(cards.last[:actions].last[:command], user_typed: true)

        expect(cards.last).to include(id: "claude-hook", actions: [{ label: "Add the start hook", command: "/claude install-hook --yes" }])
        expect(cards.last[:body]).to include("```diff")
        expect(File.exist?(File.join(claude_dir, "settings.json"))).to be(false)
      end

      describe "the start hook (install-hook)" do
        let(:settings) { File.join(claude_dir, "settings.json") }
        let(:line) do
          "[ \"$CLAUDE_CODE_SESSION_ATTENDED\" = 1 ] && #{File.join(ENV.fetch("XDG_STATE_HOME"), "samagotchi", "bin", "chi")} peer announce claude 2>/dev/null || true"
        end

        def hooks_in(file) = JSON.parse(File.read(file)).dig("hooks", "SessionStart")

        it "shows the exact lines, the merged settings as a diff, the one file it writes and how to remove it" do
          FileUtils.mkdir_p(claude_dir)
          File.write(settings, JSON.pretty_generate("model" => "opus", "hooks" => { "Stop" => [] }))

          expect(run("install-hook")).to be_nil

          card = cards.last
          expect(card).to include(id: "claude-hook", title: "Claude's start hook",
                                  actions: [{ label: "Add the start hook", command: "/claude install-hook --yes" }])
          expect(card[:body]).to include("`#{settings}`", line, "```diff", "+", "\"SessionStart\"",
                                         "To remove it, delete that SessionStart entry")
          expect(JSON.parse(File.read(settings))).to eq("model" => "opus", "hooks" => { "Stop" => [] })
        end

        it "--yes merges it into settings.json when the user typed or tapped it, keeping every other key, once" do
          FileUtils.mkdir_p(claude_dir)
          File.write(settings, JSON.generate("model" => "opus", "hooks" => { "SessionStart" => [{ "hooks" => [{ "type" => "command", "command" => "echo hi" }] }] }))

          expect(bundle.command("/claude install-hook --yes", user_typed: true)).to be_nil
          bundle.command("/claude install-hook --yes", user_typed: true)

          data = JSON.parse(File.read(settings))
          expect(data["model"]).to eq("opus")
          expect(hooks_in(settings)).to eq([{ "hooks" => [{ "type" => "command", "command" => "echo hi" }] },
                                            { "hooks" => [{ "type" => "command", "command" => line }] }])
          expect(cards.last[:body]).to include("Added to `#{settings}`")
        end

        it "never writes from a tool call or chi send: only from a command the user typed" do
          expect(run("install-hook --yes")).to eq("/claude install-hook: it writes Claude Code's settings, so it runs " \
                                                  "only when you tap Add the start hook or type it")
          expect(File.exist?(settings)).to be(false)
        end

        it "writes settings.json when there is none, and refuses one that isn't JSON, writing nothing" do
          bundle.command("/claude install-hook --yes", user_typed: true)
          expect(hooks_in(settings)).to eq([{ "hooks" => [{ "type" => "command", "command" => line }] }])

          File.write(settings, "{ not json")
          expect(bundle.command("/claude install-hook --yes", user_typed: true))
            .to start_with("/claude install-hook: #{settings} isn't JSON")
          expect(File.read(settings)).to eq("{ not json")
        end

        it "writes through a symlinked settings.json to its file (the link stays: a dotfiles repo's copy stays live)" do
          FileUtils.mkdir_p(claude_dir)
          real = File.join(tmpdir, "dotfiles-settings.json")
          File.write(real, JSON.generate("model" => "opus"))
          File.symlink(real, settings)

          bundle.command("/claude install-hook --yes", user_typed: true)
          expect(File.symlink?(settings)).to be(true)
          expect(JSON.parse(File.read(real))).to include("model" => "opus", "hooks" => { "SessionStart" => [{ "hooks" => [{ "type" => "command", "command" => line }] }] })
        end

        it "keeps settings.json's mode (a 0600 file with tokens in its env stays 0600)" do
          FileUtils.mkdir_p(claude_dir)
          File.write(settings, JSON.generate("env" => { "TOKEN" => "x" }))
          File.chmod(0o600, settings)

          bundle.command("/claude install-hook --yes", user_typed: true)
          expect(File.stat(settings).mode & 0o777).to eq(0o600)
          expect(hooks_in(settings)).to eq([{ "hooks" => [{ "type" => "command", "command" => line }] }])
        end

        it "replaces a start hook that points at a chi that is gone, and the status card says so until then" do
          FileUtils.mkdir_p(claude_dir)
          old = "[ \"$CLAUDE_CODE_SESSION_ATTENDED\" = 1 ] && /gone/bin/chi peer announce claude 2>/dev/null || true"
          File.write(settings, JSON.generate("hooks" => { "SessionStart" => [{ "hooks" => [{ "type" => "command", "command" => old }] }] }))

          run
          expect(cards.last[:body]).to include("the start hook points at a chi that is gone: add it again " \
                                               "(/claude install-skill, Add the start hook)")
          bundle.command("/claude install-hook --yes", user_typed: true)
          expect(hooks_in(settings)).to eq([{ "hooks" => [{ "type" => "command", "command" => line }] }])
          run
          expect(cards.last[:body]).not_to include("start hook")
        end

        it "leaves the Add action off once the hook is there" do
          bundle.command("/claude install-hook --yes", user_typed: true)
          run("install-skill")
          expect(cards.last[:actions]).to eq([{ label: "Install", command: "/claude install-skill --yes" }])
          expect(cards.last[:body]).to include("start hook: added")
        end
      end

      it "--yes installs it with this bundle's pair script and payload folder written in; then it is up to date" do
        expect(run("install-skill --yes")).to be_nil

        text = File.read(target)
        expect(text).to start_with("---\nname: chi-peer\n")
        expect(text).to include("sh \"#{File.join(shipped, "scripts", "pair")}\" <chi session id or URL>",
                                "Read(#{data_dir}/**)")
        expect(text).not_to include("__CHI_PEER")
        expect(cards.last[:body]).to include("Installed `#{target}`")

        run("install-skill")
        expect(cards.last).to include(actions: [{ label: "Add the start hook…", command: "/claude install-hook" }])
        expect(cards.last[:body]).to include("Installed and up to date.")
      end

      it "flags an installed skill that differs from this bundle's in the status card; not a missing or same one" do
        flag = "skill: **differs from this bundle's**: /claude install-skill (Replace)"
        run
        expect(cards.last[:body]).not_to include("skill:")

        run("install-skill --yes")
        run
        expect(cards.last[:body]).not_to include("skill:")

        File.write(target, "#{File.read(target)}my own line\n")
        run
        expect(cards.last[:body]).to include(flag)
      end

      it "shows a short diff when the installed skill differs, and Replace" do
        FileUtils.mkdir_p(File.dirname(target))
        File.write(target, "---\nname: chi-peer\n---\nmy own version\n")

        run("install-skill")

        card = cards.last
        expect(card[:actions]).to eq([{ label: "Replace", command: "/claude install-skill --yes" },
                                      { label: "Add the start hook…", command: "/claude install-hook" }])
        expect(card[:body]).to include("Installed, and different from this bundle's", "```diff\n--- installed\n+++ this bundle's",
                                       "-my own version", "more lines")
      end
    end
  end

  # codex-peer's start hook goes through the same PeerStartHook: Codex's
  # hooks.json, its own line and texts, and the append-only merge (Codex keys
  # a hook's trust by its group's index). Never a real Codex: CODEX_HOME is a
  # tmpdir.
  describe "codex-peer's start hook (hooks.json)" do
    let(:codex) do
      load_bundle(File.expand_path("../../codex-peer", __dir__), host: { session_id: session_id, cwd: tmpdir, state_dir: state_dir, messages: messages })
    end
    let(:codex_dir) { File.join(tmpdir, "codex-home") }
    let(:hooks) { File.join(codex_dir, "hooks.json") }
    let(:line) { "#{File.join(ENV.fetch("XDG_STATE_HOME"), "samagotchi", "bin", "chi")} peer announce codex 2>/dev/null || true" }

    before { ENV["CODEX_HOME"] = codex_dir } # the sandbox puts ENV back

    def hook(command) = { "hooks" => [{ "type" => "command", "command" => command }] }
    def groups = JSON.parse(File.read(hooks)).dig("hooks", "SessionStart")

    it "shows Codex's line (no sh gate), the merged hooks.json as a diff and Codex's own texts, writing nothing" do
      expect(codex.command("/codex install-hook")).to be_nil

      card = codex.cards.last
      expect(card).to include(id: "codex-hook", title: "Codex's start hook",
                              actions: [{ label: "Add the start hook", command: "/codex install-hook --yes" }])
      expect(card[:body]).to include("```sh\n#{line}\n```", "`#{hooks}`", "--- hooks.json now", "+++ with the start hook",
                                     "pairs with a session that waits", "never config.toml",
                                     "Codex reviews it before it runs", "To remove it, delete that SessionStart entry")
      expect(card[:body]).not_to include("CLAUDE_CODE_SESSION_ATTENDED", "settings.json", "a resume keeps its pairing")
      expect(File.exist?(hooks)).to be(false)
    end

    it "--yes appends one group, every other group in its place (their trust is index-keyed), and says to review it" do
      FileUtils.mkdir_p(codex_dir)
      File.write(hooks, JSON.generate("hooks" => { "SessionStart" => [hook("echo a"), hook("echo b")], "Stop" => [hook("echo s")] },
                                      "x" => 1))

      expect(codex.command("/codex install-hook --yes", user_typed: true)).to be_nil

      data = JSON.parse(File.read(hooks))
      expect(data).to include("x" => 1, "hooks" => include("Stop" => [hook("echo s")]))
      expect(groups).to eq([hook("echo a"), hook("echo b"), hook(line)])
      expect(codex.cards.last[:body]).to eq("Added to `#{hooks}`. Codex asks you to review it the next time it starts: " \
                                            "choose Review hooks (or `/hooks`) and trust it; until then Codex skips it. A " \
                                            "Codex started with `/codex start` stops on that screen in its kitty window " \
                                            "the first time: Show it.")
      codex.command("/codex install-hook --yes", user_typed: true)
      expect(groups).to eq([hook("echo a"), hook("echo b"), hook(line)])
    end

    it "replaces a stale line in place, and the status card says to add it again and trust it in Codex" do
      FileUtils.mkdir_p(codex_dir)
      old = "/gone/bin/chi peer announce codex 2>/dev/null || true"
      File.write(hooks, JSON.generate("hooks" => { "SessionStart" => [hook("echo a"), hook(old), hook("echo b")] }))

      codex.command("/codex")
      expect(codex.cards.last[:body]).to include("the start hook points at a chi that is gone: add it again (/codex " \
                                                 "install-skill, Add the start hook), then trust it in Codex (it is a " \
                                                 "changed hook)")
      codex.command("/codex install-hook --yes", user_typed: true)
      expect(groups).to eq([hook("echo a"), hook(line), hook("echo b")])
    end

    it "refuses a hooks that isn't an object, or a SessionStart that isn't a list, rewriting nothing, with the line" do
      FileUtils.mkdir_p(codex_dir)
      [{ "hooks" => [hook("echo a")] }, { "hooks" => { "SessionStart" => { "x" => hook("echo a") } } }].each do |data|
        File.write(hooks, JSON.generate(data))

        expect(codex.command("/codex install-hook --yes", user_typed: true))
          .to eq("/codex install-hook: #{hooks}'s hooks aren't an object with a SessionStart list, so chi won't rewrite " \
                 "them: add the line by hand: `#{line}`")
        expect(JSON.parse(File.read(hooks))).to eq(data)
      end
    end

    it "never writes from a tool call or a chi send-run command: only from one the user typed or tapped" do
      expect(codex.command("/codex install-hook --yes")).to eq("/codex install-hook: it writes Codex's settings, so it " \
                                                               "runs only when you tap Add the start hook or type it")
      expect(File.exist?(hooks)).to be(false)
    end

    it "leaves the Add action off once the hook is there, naming hooks.json" do
      codex.command("/codex install-hook --yes", user_typed: true)
      codex.command("/codex install-skill")

      expect(codex.cards.last[:actions]).to eq([{ label: "Install", command: "/codex install-skill --yes" }])
      expect(codex.cards.last[:body]).to include("start hook: added (`#{hooks}`)")
    end
  end
end
