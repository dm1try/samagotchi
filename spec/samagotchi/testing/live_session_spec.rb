# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"
require "samagotchi/testing/rspec"

# Samagotchi::Testing::LiveSession: whole turns of a real Engine with a
# small bundle in it, the model's answers written by the test.
RSpec.describe "The test kit's live session", :bundle do
  let(:tmpdir) { Dir.mktmpdir("kit-live-") }
  let(:unscripted) { Samagotchi::Testing::LiveSession::Unscripted }
  let(:hook_failed) { Samagotchi::Testing::HookFailed }

  after { FileUtils.rm_rf(tmpdir) }

  # A bundle named live whose register runs +body+; +sha+ replaces the recorded one.
  def write_bundle(body, sha: nil, folder: "live")
    source = "class Plugin\n  def register(chi)\n    #{body}\n  end\nend\n"
    dir = File.join(tmpdir, folder)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    File.write(File.join(dir, "manifest.yml"), <<~YAML)
      name: live
      version: 0.1.0
      settings: [word, other]
      plugin:
        file: plugin.rb
        sha256: sha256:#{sha || Digest::SHA256.hexdigest(source)}
    YAML
    dir
  end

  def live(body, **) = start_session(write_bundle(body), **)

  def copy_shipped(name)
    source = File.join(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR, name)
    dir = File.join(tmpdir, "copied", name)
    FileUtils.mkdir_p(File.dirname(dir))
    FileUtils.cp_r(source, dir)
    dir
  end

  def command_session
    live(<<~RUBY)
      @release = Queue.new
      chi.on(:after_tool_call) { |_event, ctx| ctx.card(id: "kit-card", title: "open", body: "open") }
      chi.on(:after_turn) { |_event, ctx| ctx.card(id: "kit-card", title: "closed", body: "closed") }
      chi.command("/nudge", "nudge", anytime: true) do |_args, ctx|
        ctx.steer("nudge") ? nil : "no turn running"
      end
      chi.command("/late", "late", anytime: true) { |_args, ctx| ctx.steer("late") }
      chi.command("/where", "where", anytime: true) { |_args, _ctx| Dir.pwd }
      chi.command("/ask", "ask", anytime: true) { |_args, ctx| ctx.ask_user(question: "Go?", options: %w[yes no]) }
      chi.command("/wait", "wait", anytime: true) { |_args, _ctx| @release.pop }
      chi.command("/release", "release", anytime: true) { |_args, _ctx| @release << true; "released" }
      chi.command("/private", "private", anytime: true, private: true) { |_args, ctx| ctx.reply(title: "private", body: "ok") }
      chi.command("/fail", "fail", anytime: true) { |_args, _ctx| raise "boom" }
      chi.command("/not-anytime", "not anytime") { "not anytime" }
    RUBY
  end

  def engine(session) = session.instance_variable_get(:@engine)

  describe "a turn" do
    it "runs the scripted tool call for real, in the session's folder, and a hook's steer lands in the conversation" do
      session = live(<<~RUBY)
        chi.on(:after_tool_call) { |event, ctx| ctx.steer("saw \#{event[:call][:content]}: \#{event[:result][/^kit.*/]}") }
      RUBY

      answer = session.turn("go", answers: [{ tool: "execute", args: { command: "echo kit-$((40 + 2)); basename $PWD" } }, "done"])

      expect(answer).to eq("done")
      expect(session.steers).to eq([Samagotchi::Testing::Steer.new(text: "saw echo kit-$((40 + 2)); basename $PWD: kit-42", hook: "live")])
      expect(session.messages.map { |message| message[:role] }).to eq(%w[system user model tool_response user model])
      expect(session.messages[3][:content]).to include("kit-42\nwork\n")
    end

    it "sends the model the conversation so far, over two turns: each request adds at the end only" do
      session = live("")
      session.turn("one", answers: [{ tool: "execute", args: { command: "true" } }, { text: "first", thinking: "hm" }])
      expect(session.turn("two", answers: ["second"])).to eq("second")

      first, second, third = session.requests.map(&:messages)
      expect(first.map { |message| message[:role] }).to eq(%w[system user])
      expect(first.last).to eq({ role: "user", content: "one", tool_calls: [] })
      expect(second[0...first.size]).to eq(first)
      expect(second[first.size]).to eq({ role: "assistant", content: "", tool_calls: [{ tool: "execute", args: { "command" => "true" } }] })
      expect(third[0...second.size]).to eq(second)
      expect(third[second.size..].map { |message| message[:content] }).to eq(%w[first two])
      expect(session.requests.map(&:tools).uniq.size).to eq(1)
      expect(session.requests.first.tools).to include("execute", "read")
    end

    it "starts from the messages given" do
      session = live("", messages: [{ role: "user", content: "before" }, { role: "model", content: "yes" }])
      session.turn("now", answers: ["ok"])
      expect(session.requests.first.messages.drop(1).map { |message| message[:content] }).to eq(%w[before yes now])
    end

    it "is nil when a hook stopped it, and answers may be left" do
      session = live("chi.on(:before_tool_call) { |_event, ctx| ctx.stop_turn('enough') }")
      expect(session.turn("go", answers: [{ tool: "execute", args: { command: "true" } }, "never"])).to be_nil
      expect(session.requests.size).to eq(1)
    end

    it "fires after_turn inside the turn with the answer without its thinking; a card shown later isn't in the turn" do
      session = live(<<~RUBY)
        chi.on(:after_turn) do |event, ctx|
          ctx.card(title: "in", body: "\#{event[:answer]} \#{ctx.turn_running?}")
          Thread.new do
            sleep(0.005) while ctx.turn_running?
            ctx.card(title: "after", body: ctx.frontend.to_s)
          end
        end
      RUBY
      session.turn("go", answers: [{ text: "the answer", thinking: "SECRET" }])

      wait_for("the second card") { session.cards.size == 2 }
      expect(session.cards.map { |card| card.slice(:source, :title, :body, :in_turn) })
        .to eq([{ source: "live", title: "in", body: "the answer true", in_turn: true },
                { source: "live", title: "after", body: "worker", in_turn: false }])
      expect(session.messages.last).to include(content: "the answer", thinking: "SECRET")
    end
  end

  describe "commands and callable answers" do
    let(:call) { { tool: "execute", args: { command: "true" } } }

    it "runs an anytime command from a callable answer and closes the card at the turn's end" do
      session = command_session
      nudge = lambda do
        expect(session.cards.last).to include(title: "open", in_turn: true)
        expect(session.command("/nudge")).to be_nil
        call
      end

      answer = session.turn("go", answers: [call, call, nudge, -> { { text: "found it" } }])

      expect(answer).to eq("found it")
      expect(session.steers.map(&:text)).to eq(["nudge"])
      expect(session.cards.last).to include(title: "closed", body: "closed")
    end

    it "drops a steer queued by a callable that returns the final text" do
      session = command_session
      late = lambda do
        session.command("/late")
        "found it"
      end

      expect(session.turn("go", answers: [call, call, late])).to eq("found it")
      expect(session.steers).to be_empty
      expect(session.cards.last).to include(title: "closed", body: "closed")
    end

    it "runs commands between turns in the session's folder" do
      session = command_session

      expect(session.command("/nudge")).to eq("no turn running")
      expect(session.command("/where")).to eq(sandbox.work_dir)
    end

    it "runs a private command mid-turn and returns its reply" do
      session = command_session
      private_answer = lambda do
        reply = session.command("/private")
        expect(reply).to be_a(Samagotchi::Plugin::Reply)
        call
      end

      expect(session.turn("go", answers: [call, private_answer, "done"])).to eq("done")
    end

    it "refuses unknown, core, non-anytime and failing commands" do
      session = command_session

      expect { session.command("/missing") }.to raise_error(ArgumentError, /no bundle command matches/)
      expect { session.command("/model") }.to raise_error(ArgumentError, /no bundle command matches/)
      expect(session.command("/not-anytime")).to eq("not anytime")
      expect { session.command("/fail") }.to raise_error(RuntimeError, "/fail: RuntimeError: boom")

      not_anytime = lambda do
        session.command("/not-anytime")
        "done"
      end
      expect { session.turn("go", answers: [not_anytime]) }.to raise_error(ArgumentError, /is no anytime command/)
    end

    it "refuses a callable that returns another callable" do
      session = live("")
      nested = -> { -> { "done" } }

      expect { session.turn("go", answers: [nested]) }
        .to raise_error(ArgumentError, "an answer callable returned a callable")
    end

    it "leaves a mid-turn command question for the turn after the callable rescued the first error" do
      session = command_session
      first = nil
      ask = lambda do
        begin
          session.command("/ask")
        rescue Samagotchi::Testing::LiveSession::Unscripted => e
          first = e
        end
        "found it"
      end

      expect { session.turn("go", answers: [ask]) }.to raise_error(unscripted, /nobody to answer: Go\?/)
      expect(first).to be_a(unscripted)
      expect(first.message).to include("Go?")
    end

    it "raises Unscripted once between turns, then turns and closes cleanly" do
      session = command_session

      expect { session.command("/ask") }.to raise_error(unscripted, /nobody to answer: Go\?/)
      expect(session.turn("go", answers: ["done"])).to eq("done")
      expect { session.close }.not_to raise_error
    end

    it "times out a command handler and releases it before the session closes" do
      session = command_session
      stub_const("Samagotchi::Testing::LiveSession::COMMAND_TIMEOUT", 0.05)

      expect { session.command("/wait") }.to raise_error(RuntimeError, "/wait did not finish within 0.05 seconds")
      expect(session.command("/release")).to eq("released")
      wait_for("the wait handler") { engine(session).instance_variable_get(:@anytime_threads).none?(&:alive?) }
    end
  end

  it "has the lines shown to the user, in the form a loaded bundle's have, in a turn and between turns" do
    body = <<~RUBY
      chi.on(:after_turn) do |_event, ctx|
        ctx.notify("done", level: :warn, fallback_for: :display)
        Thread.new do
          sleep(0.005) while ctx.turn_running?
          ctx.notify("later")
        end
      end
    RUBY
    session = live(body)
    session.turn("go", answers: ["ok"])
    wait_for("the second line") { session.notices.size == 2 }

    loaded = load_bundle(write_bundle(body), host: { running: false })
    loaded.fire(:after_turn)
    wait_for("the second line") { loaded.notices.size == 2 }
    expect(session.notices).to eq(loaded.notices)
    expect(session.notices.map(&:to_h))
      .to eq([{ text: "done", level: :warn, hook: "plugin.rb (bundle live)", fallback_for: :display },
              { text: "later", level: :info, hook: "plugin.rb (bundle live)", fallback_for: nil }])
  end

  describe "the bundle's edges" do
    let(:edges) do
      <<~RUBY
        chi.on(:before_turn) do |event, ctx|
          answer = ctx.http.request(:get, "http://127.0.0.1:9/x").body
          child = ctx.sessions.fork(messages: [], title: event[:prompt])
          side = ctx.ask_model(messages: [], prompt: "short?")
          ctx.card(title: "VERSION", body: [answer, child, side].join(" "))
        end
      RUBY
    end

    it "gives ctx.http, ctx.sessions and ctx.ask_model the doubles, after a reload of the bundle too" do
      session = live(edges.sub("VERSION", "v1"))
      session.http.stub(:get, "http://127.0.0.1:9/x", body: "stubbed")
      session.model_answers << "side one" << "side two"
      session.turn("one", answers: ["ok"])

      changed = write_bundle(edges.sub("VERSION", "v2"), folder: "changed")
      expect(engine(session).reload_plugin("live", ask: ->(_) {}, from: changed).kind).to eq(:reloaded)
      session.turn("two", answers: ["ok"])

      expect(session.cards.map { |card| [card[:title], card[:body]] }).to eq([["v1", "stubbed fork-1 side one"], ["v2", "stubbed fork-2 side two"]])
      expect(session.http.requests.size).to eq(2)
      expect(session.sessions.calls_to(:fork).map { |call| call.options[:title] }).to eq(%w[one two])
      expect(session.model_requests.map { |request| [request.source, request.request.last[:content]] }).to eq([["live", "short?"]] * 2)
    end

    it "tells the teardown which requests no stub answered" do
      session = live("chi.on(:before_turn) { |_event, ctx| ctx.http.request(:get, 'http://127.0.0.1:9/x') rescue nil }")
      session.turn("go", answers: ["ok"])
      expect(leave_sandbox.map(&:url)).to eq(["http://127.0.0.1:9/x"])
    end

    it "adds settings: to what sandbox.config wrote" do
      sandbox.config("execute" => { "description" => false }, "bundles" => { "live" => { "word" => "kept", "other" => 1 } })
      session = live("chi.on(:before_turn) { |_event, ctx| ctx.card(title: ctx.settings.to_a.join(' ')) }", settings: { other: 2 })
      session.turn("go", answers: ["ok"])

      expect(session.cards.map { |card| card[:title] }).to eq(["word kept other 2"])
      expect(Samagotchi::Config.get("execute.description")).to be(false)
    end
  end

  describe "a script that doesn't fit" do
    it "raises when the model is asked more often than the script answers" do
      session = live("")
      expect { session.turn("go", answers: [{ tool: "execute", args: { command: "true" } }]) }
        .to raise_error(unscripted, "the model was asked a 2nd time in this turn, and answers: has 1")
      expect { session.turn("go", answers: []) }.to raise_error(unscripted, /asked a 1st time in this turn, and answers: has 0/)
    end

    it "raises when a finished turn left answers over" do
      expect { live("").turn("go", answers: %w[done two three]) }.to raise_error(unscripted, "1 of 3 answers was used")
    end

    it "refuses an answer of another form" do
      session = live("")
      [{ tool: "read", text: "x" }, { thinking: "x" }, {}, 3].each do |answer|
        expect { session.turn("go", answers: [answer]) }.to raise_error(ArgumentError, /an answer is "text"/)
      end
      expect(session.requests).to be_empty
    end
  end

  # Each would wait for ever: nobody answers in a test.
  describe "a question to the user" do
    it "ends the turn with the question's text: the model's, a hook's, an approval's" do
      asks = live("")
      question = { tool: "ask_user_question", args: { question: "Which size?", options: %w[small large] } }
      expect { asks.turn("go", answers: [question, "done"]) }.to raise_error(unscripted, /nobody to answer: Which size\?/)

      hook = live("chi.on(:before_turn) { |_event, ctx| ctx.ask_user(question: 'Go on?', options: %w[yes no]) }")
      expect { hook.turn("go", answers: ["done"]) }.to raise_error(unscripted, /nobody to answer: Go on\?/)

      sandbox.config("guardrails" => { "rules" => [{ "id" => "no-touch", "tool" => "shell", "command" => "touch", "verdict" => "ask", "reason" => "makes a file" }] })
      approval = live("")
      expect { approval.turn("go", answers: [{ tool: "execute", args: { command: "touch made" } }, "done"]) }
        .to raise_error(unscripted, /nobody to answer: .*touch made/m)
      expect(File).not_to exist(File.join(sandbox.work_dir, "made"))
    end

    it "asked between turns is told by the next turn, or by close" do
      signal = File.join(tmpdir, "ask-now")
      session = live(<<~RUBY)
        chi.on(:after_turn) do |_event, ctx|
          Thread.new do
            sleep(0.005) until File.exist?(#{signal.inspect})
            ctx.ask_user(question: "Late?", options: %w[a b])
            File.delete(#{signal.inspect})
          end
        end
      RUBY
      ask_late = lambda do
        session.turn("go", answers: ["ok"])
        FileUtils.touch(signal)
        wait_for("the question") { !File.exist?(signal) }
      end

      ask_late.call
      expect { session.turn("again", answers: ["ok"]) }.to raise_error(unscripted, /nobody to answer: Late\?/)
      expect(session.requests.size).to eq(1)

      ask_late.call
      expect { leave_sandbox }.to raise_error(unscripted, /Late\?/)
      expect(Samagotchi::Testing::Sandbox.current).to be_nil
      expect(leave_sandbox).to eq([])
    end
  end

  describe "a shipped bundle copied out of chi's folder" do
    it "runs a whole turn, even with unrelated folders beside it" do
      dir = copy_shipped("loop-guard")
      FileUtils.mkdir_p(File.join(tmpdir, "unrelated"))
      File.write(File.join(tmpdir, "unrelated", "manifest.yml"), "name: unrelated\nversion: 1.0.0\n")

      expect(start_session(dir).turn("go", answers: ["done"])).to eq("done")
    end

    it "still refuses a wrong sha256" do
      dir = copy_shipped("loop-guard")
      plugin = File.join(dir, "plugin.rb")
      File.write(plugin, "#{File.read(plugin)}\n# changed\n")

      expect { start_session(dir) }
        .to raise_error(Samagotchi::MemoryBundle::Installer::InstallError, /Checksum mismatch for plugin plugin\.rb/)
    end

    it "still refuses a requires_chi this chi doesn't meet" do
      dir = copy_shipped("loop-guard")
      path = File.join(dir, "manifest.yml")
      manifest = YAML.safe_load_file(path)
      manifest["requires_chi"] = ">= 99.0"
      File.write(path, YAML.dump(manifest))

      expect { start_session(dir) }
        .to raise_error(Samagotchi::MemoryBundle::Installer::InstallError,
                        "loop-guard can't be installed: it requires chi >= 99.0 (this is chi #{Samagotchi::VERSION}) " \
                        "(chi update, or --force to install it anyway)")
    end
  end

  describe "a failing bundle" do
    it "raises what a hook raised, each time, though chi goes on without it" do
      session = live("chi.on(:after_turn) { |_event, _ctx| raise 'broken hook' }")
      2.times do
        expect { session.turn("go", answers: ["ok"]) }.to raise_error(hook_failed, /\(bundle live\) after_turn hook raised on after_turn: RuntimeError: broken hook/)
      end
      expect(session.messages.last[:content]).to eq("ok")
    end

    it "raises when the plugin doesn't load, or isn't what the manifest says, and leaves no session" do
      expect { live("raise 'no start'") }.to raise_error(RuntimeError, /plugin plugin\.rb \(bundle live\).*no start/)
      expect { start_session(write_bundle("", sha: "0" * 64)) }.to raise_error(Samagotchi::MemoryBundle::Installer::InstallError, /Checksum mismatch for plugin plugin\.rb/)
      expect(leave_sandbox).to eq([])
    end
  end

  # In a process of its own, on the kit alone: WebMock, which the suite
  # loads, would stop a request before its socket.
  it "opens no socket, and leaves no thread, sandbox or changed folder after close" do
    script = <<~RUBY
      require "socket"
      require "samagotchi/testing"
      sockets = []
      trace = TracePoint.new(:c_call) { |tp| sockets << tp.self.class if tp.method_id == :initialize && tp.self.is_a?(BasicSocket) }
      before = [Thread.list, ENV.to_h, Dir.pwd]
      trace.enable
      session = Samagotchi::Testing::LiveSession.start(ARGV.fetch(0))
      2.times { session.turn("go", answers: [{ tool: "execute", args: { command: "true" } }, "done"]) }
      session.close
      session.close
      trace.disable
      raise "sockets: \#{sockets}" if sockets.any?
      raise "left behind" unless [Thread.list, ENV.to_h, Dir.pwd] == before && Samagotchi::Testing::Sandbox.current.nil?
      print "clean"
    RUBY
    dir = write_bundle("chi.service(:beat, eager: true) { |service| t = Thread.new { sleep }; service.on_stop { t.kill.join }; t }")
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.expand_path("../../../lib", __dir__), "-e", script, dir)
    expect([out, status.success?]).to eq(["clean", true]), err
  end
end
