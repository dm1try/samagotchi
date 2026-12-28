# frozen_string_literal: true

require "json"
require "rbconfig"
require "tmpdir"
require "samagotchi/session"
require "support/fake_provider_server"

# `chi -p … --non-interactive` as a script or a parent agent runs it: stdout
# holds the answer alone, everything else goes to stderr, and the exit
# status says how the turn ended (a fake model server answers). The answer
# on stdout alone and Ctrl-C (a signal to the process) run a real bin/chi;
# the rest fork it (ChiCli#fork_chi).
RSpec.describe "chi -p --non-interactive" do
  # No server: a dead port (9), so the turn fails at once.
  def chi_env(dir, server)
    write_chat_host(dir, server)
    isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model", "SAMAGOTCHI_RETRY_MAX" => "0")
  end

  # chi *args in its own temp home, forked or with +spawn+ a real process:
  # [stdout, stderr, status, the session ids kept].
  def chi_p(*args, server: nil, spawn: false)
    Dir.mktmpdir do |dir|
      out, err, status = run_or_fork_chi(*args, spawn: spawn, env: chi_env(dir, server), chdir: dir)
      sessions = File.join(dir, "state", "samagotchi", "sessions")
      kept = Dir.glob(File.join(sessions, "*.json")).map { |path| File.basename(path, ".json") }
      [out, err, status, kept]
    end
  end

  it "refuses a known flag as the prompt value with a usage error" do
    out, err, status, kept = chi_p("-p", "--non-interactive", "text")

    expect(status.exitstatus).to eq(2)
    expect(out).to eq("")
    expect(err).to eq("Error: -p needs the prompt text right after it (got the flag --non-interactive) (see chi --help)\n")
    expect(kept).to be_empty
  end

  it "refuses a short flag or an attached --prompt= value that is a known flag" do
    [%w[-p -v], %w[--prompt=--verbose]].each do |args|
      _out, err, status, = chi_p(*args)

      expect(status.exitstatus).to eq(2), args.join(" ")
      expect(err).to include("needs the prompt text right after it (got the flag")
    end
  end

  it "allows a prompt beginning with an unrecognized flag-like string" do
    server = FakeProviderServer.start
    server.answer("PONG")

    out, err, status, = chi_p("-p", "--not-a-chi-flag", "--non-interactive", server: server)

    expect(status.exitstatus).to eq(0), err
    expect(out).to eq("PONG\n")
  ensure
    server&.stop
  end

  it "prints the answer alone on stdout, and the session line on stderr first" do
    server = FakeProviderServer.start
    server.answer("PONG")

    out, err, status, kept = chi_p("-p", "hi", "--non-interactive", server: server, spawn: true)

    expect(status.exitstatus).to eq(0), err
    expect(out).to eq("PONG\n")
    expect(err).to eq("Session: #{kept.first}\n")
  ensure
    server&.stop
  end

  it "exits 1 with a line on stderr and nothing on stdout when the answer is empty" do
    server = FakeProviderServer.start
    server.answer("")

    out, err, status, = chi_p("-p", "hi", "--non-interactive", server: server)

    expect(status.exitstatus).to eq(1), err
    expect(out).to eq("")
    expect(err).to include("chi: the model gave an empty answer\n")
  ensure
    server&.stop
  end

  # A hook that stops the turn (loop-guard, cost-cap, work-cap do): no
  # answer comes, so the run fails and its last line says who and why.
  describe "a turn a hook stopped" do
    # chi's run with config.yml's hook +event+: a Stopper whose #call is +body+.
    # @return [Array] stdout, stderr, status, [the saved session, id first]
    def stopped_run(event, body, *args, config: "", **answer)
      server = FakeProviderServer.start
      server.answer("half an answer", **answer)
      Dir.mktmpdir do |dir|
        write_chat_host(dir, server, "hooks:\n  #{event}:\n    - path: stopper.rb\n#{config}")
        hooks = File.join(dir, "config", "samagotchi", "hooks")
        FileUtils.mkdir_p(hooks)
        File.write(File.join(hooks, "stopper.rb"), "class Stopper\n  def call(event)\n    #{body}\n  end\nend\n")
        env = isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model", "SAMAGOTCHI_RETRY_MAX" => "0")
        out, err, status = run_or_fork_chi("-p", "hi", "--non-interactive", *args, spawn: false, env: env, chdir: dir)
        id = err[/\ASession: (\S+)/, 1]
        saved = JSON.parse(File.read(File.join(dir, "state", "samagotchi", "sessions", "#{id}.json")))
        return [out, err, status, id, saved]
      end
    ensure
      server&.stop
    end

    let(:thinking) { "I look at the file again. " * 120 }

    it "exits 1 with who stopped it, why and how to go on, and nothing on stdout" do
      out, err, status, id, saved = stopped_run("before_generation", 'event[:stop_turn].call("went\nround in circles")')

      expect(status.exitstatus).to eq(1), err
      expect(out).to eq("")
      expect(err.lines.last).to eq("chi: the turn was stopped by stopper.rb (config): went round in circles; continue it with: chi --resume #{id}\n")
      # The hook's own notice stays above it.
      expect(err).to include("stopped the turn: went")
      expect(saved["last_turn"]).to include("outcome" => "canceled", "cancel_reason" => "hook", "stopped_by" => "stopper.rb (config)")
    end

    it "keeps its line the last one, after an after_turn hook's notice" do
      body = 'event[:type] == :after_turn ? event[:notify].call("bye") : event[:stop_turn].call("over the cap")'
      _out, err, _status, id, = stopped_run("before_generation", body, config: "  after_turn:\n    - path: stopper.rb\n")

      expect(err.lines.last(2).map(&:chomp)).to eq(
        ["hook> bye", "chi: the turn was stopped by stopper.rb (config): over the cap; continue it with: chi --resume #{id}"]
      )
    end

    it "says the same of a turn stopped before the model was asked" do
      out, err, status, id, = stopped_run("before_turn", 'event[:stop_turn].call("over the cap")')

      expect([out, status.exitstatus]).to eq(["", 1]), err
      expect(err.lines.last).to eq("chi: the turn was stopped by stopper.rb (config): over the cap; continue it with: chi --resume #{id}\n")
    end

    it "says why when a cut generation has no retry left (the cut gives no notice of its own)" do
      out, err, status, id, = stopped_run("generation_progress", 'event[:stop_generation].call("its thinking went round")',
                                          config: "retry:\n  empty_answer: 0\n", reasoning: thinking, finish_reason: nil, hold: true)

      expect([out, status.exitstatus]).to eq(["", 1]), err
      expect(err.lines.map(&:chomp)).to eq(
        ["Session: #{id}", "chi: the turn was stopped by stopper.rb (config): its thinking went round; continue it with: chi --resume #{id}"]
      )
    end
  end

  # Ctrl-C mid-turn (the model is still streaming): exit 130, the prompt
  # saved for --resume, no backtrace.
  it "exits 130 at a Ctrl-C and keeps the session with the prompt" do
    server = FakeProviderServer.start
    server.answer("thinking about it", finish_reason: nil, hold: true)
    Dir.mktmpdir do |dir|
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      pid = Process.spawn(chi_env(dir, server), RbConfig.ruby, ChiCli::CHI, "-p", "count slowly", "--non-interactive",
                          in: File::NULL, out: out_w, err: err_w, chdir: dir)
      out_w.close
      err_w.close
      wait_for("the turn's chat request", timeout: 15) { server.chat_requests.any? }
      Process.kill("INT", pid)
      _, status = Process.wait2(pid)
      out = out_r.read
      err = err_r.read

      expect(status.exitstatus).to eq(130), err
      expect(out).to eq("")
      id = err[/\ASession: (\S+)/, 1]
      expect(err).not_to include("from ")
      expect(err.lines.last).to eq("chi: canceled (Ctrl-C); the session is kept: continue it with chi --resume #{id}\n")
      expect(saved_messages(id, state_dir: File.join(dir, "state", "samagotchi", "sessions"))).to include(include("role" => "user", "content" => "count slowly"))
    ensure
      Process.kill("KILL", pid) if pid && !status
    end
  ensure
    server&.stop
  end

  # A stream that showed a chunk and then went quiet (held open) fails at
  # server.stream_idle_timeout, not the 600 s read timeout: the error, the
  # --resume line, exit 1 (retry.max 0: not asked again).
  it "fails a stalled stream with the stalled error and the --resume line" do
    server = FakeProviderServer.start
    server.answer("half an ans", finish_reason: nil, hold: true)
    Dir.mktmpdir do |dir|
      env = chi_env(dir, server).merge("SAMAGOTCHI_SERVER_STREAM_IDLE_TIMEOUT" => "1")
      out, err, status = run_or_fork_chi("-p", "go on", "--non-interactive", spawn: false, env: env, chdir: dir)

      expect(status.exitstatus).to eq(1), err
      expect(out).to eq("")
      id = err[/\ASession: (\S+)/, 1]
      lines = err.lines.map(&:chomp)
      expect(lines[1]).to start_with("Error: the model's stream stalled on host ")
      expect(lines[1]).to include("no output for 1s (stream_idle_timeout); try again later or pick another model (/model)")
      expect(lines.last).to eq("chi: the session is kept with your prompt; continue it with: chi --resume #{id}")
      expect(server.chat_requests.size).to eq(1)
    end
  ensure
    server&.stop
  end

  # A served model (the default host's `served`) on a host that lists two:
  # the refusal is the turn's failure line, as a provider error's is.
  it "fails a served model's turn on a host listing several with the refusal and the --resume line" do
    server = FakeProviderServer.new
    server.start
    server.default("/v1/models", json: { "data" => [{ "id" => "a" }, { "id" => "b" }] })
    Dir.mktmpdir do |dir|
      env = chi_env(dir, server).merge("SAMAGOTCHI_DEFAULT_MODEL" => "served")
      out, err, status = run_or_fork_chi("-p", "hi", "--non-interactive", spawn: false, env: env, chdir: dir)

      expect(status.exitstatus).to eq(1), err
      expect(out).to eq("")
      lines = err.lines.map(&:chomp)
      expect(lines).to include("Error: host default lists 2 models (a, b); served needs exactly one: pick one with /model")
      expect(lines.last).to start_with("chi: the session is kept with your prompt")
      expect(server.chat_requests).to be_empty
    end
  ensure
    server&.stop
  end

  # A native host whose listing answers but can't be read, with nothing
  # known: a refusal naming the host, never a chi error.
  it "fails a served model's turn whose host's listing can't be read with a line naming the host" do
    server = FakeProviderServer.new
    server.start
    server.default("/models", body: "not a model list")
    Dir.mktmpdir do |dir|
      env = isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "served", "SAMAGOTCHI_SERVER_HOST" => "127.0.0.1",
                                  "SAMAGOTCHI_SERVER_PORT" => server.port.to_s, "SAMAGOTCHI_RETRY_MAX" => "0")
      _out, err, status = run_or_fork_chi("-p", "hi", "--non-interactive", spawn: false, env: env, chdir: dir)

      expect(status.exitstatus).to eq(1), err
      expect(err).to include("Error: host default couldn't list its models: ")
      expect(err).not_to include("chi error")
      expect(server.requests.count { |r| r.path == "/models" }).to eq(1)
    end
  ensure
    server&.stop
  end

  # A failed first turn: the session line comes first, then the error, then
  # how to go on; the session is kept with the prompt, so --resume retries.
  it "says before the error which session it is, and after it that the session is kept" do
    out, err, status, kept = chi_p("-p", "hello there", "--non-interactive")

    expect(status.exitstatus).to eq(1)
    expect(out).to eq("")
    expect(kept.size).to eq(1)
    id = kept.first
    lines = err.lines.map(&:chomp)
    expect(lines.first).to eq("Session: #{id}")
    expect(lines[1]).to start_with("Error: can't reach host")
    expect(lines.last).to eq("chi: the session is kept with your prompt; continue it with: chi --resume #{id}")
    expect(lines.size).to eq(3)
  end
end
