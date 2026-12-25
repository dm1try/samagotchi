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
    isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model", "SAMAGOTCHI_SERVER_HOST" => "127.0.0.1",
                          "SAMAGOTCHI_SERVER_PORT" => (server&.port || 9).to_s, "SAMAGOTCHI_RETRY_MAX" => "0")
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

  def answer(text)
    ["data: #{JSON.generate(content: text, stop: true)}\n\n"]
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
    server.default("/completion", sse: answer("PONG"))

    out, err, status, = chi_p("-p", "--not-a-chi-flag", "--non-interactive", server: server)

    expect(status.exitstatus).to eq(0), err
    expect(out).to eq("PONG\n")
  ensure
    server&.stop
  end

  it "prints the answer alone on stdout, and the session line on stderr first" do
    server = FakeProviderServer.start
    server.default("/completion", sse: answer("PONG"))

    out, err, status, kept = chi_p("-p", "hi", "--non-interactive", server: server, spawn: true)

    expect(status.exitstatus).to eq(0), err
    expect(out).to eq("PONG\n")
    # Then the native loop's own line (NativeLoopNotice): one-shot shows it too.
    expect(err).to match(/\ASession: #{kept.first}\nconfig> warning: a later release removes chi's old way [^\n]+\n\z/)
  ensure
    server&.stop
  end

  it "exits 1 with a line on stderr and nothing on stdout when the answer is empty" do
    server = FakeProviderServer.start
    server.default("/completion", sse: answer(""))

    out, err, status, = chi_p("-p", "hi", "--non-interactive", server: server)

    expect(status.exitstatus).to eq(1), err
    expect(out).to eq("")
    expect(err).to include("chi: the model gave an empty answer\n")
  ensure
    server&.stop
  end

  # Ctrl-C mid-turn (the model is still streaming): exit 130, the prompt
  # saved for --resume, no backtrace.
  it "exits 130 at a Ctrl-C and keeps the session with the prompt" do
    server = FakeProviderServer.start
    server.default("/completion", sse: ["data: #{JSON.generate(content: "thinking about it", stop: false)}\n\n"], hold: true)
    Dir.mktmpdir do |dir|
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      pid = Process.spawn(chi_env(dir, server), RbConfig.ruby, ChiCli::CHI, "-p", "count slowly", "--non-interactive",
                          in: File::NULL, out: out_w, err: err_w, chdir: dir)
      out_w.close
      err_w.close
      wait_for("the turn's /completion request", timeout: 15) { server.requests.any? { |r| r.path == "/completion" } }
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
    server.default("/completion", sse: ["data: #{JSON.generate(content: "half an ans", stop: false)}\n\n"], hold: true)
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
      expect(server.requests.count { |r| r.path == "/completion" }).to eq(1)
    end
  ensure
    server&.stop
  end

  # A served model (the default host's `served`) on a host that lists two:
  # the refusal is the turn's failure line, as a provider error's is.
  it "fails a served model's turn on a host listing several with the refusal and the --resume line" do
    server = FakeProviderServer.new
    server.start
    server.default("/models", json: { "data" => [{ "id" => "a" }, { "id" => "b" }] })
    Dir.mktmpdir do |dir|
      env = chi_env(dir, server).merge("SAMAGOTCHI_DEFAULT_MODEL" => "served")
      out, err, status = run_or_fork_chi("-p", "hi", "--non-interactive", spawn: false, env: env, chdir: dir)

      expect(status.exitstatus).to eq(1), err
      expect(out).to eq("")
      lines = err.lines.map(&:chomp)
      expect(lines).to include("Error: host default lists 2 models (a, b); served needs exactly one: pick one with /model")
      expect(lines.last).to start_with("chi: the session is kept with your prompt")
      expect(server.requests.map(&:path)).not_to include("/completion")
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
      env = chi_env(dir, server).merge("SAMAGOTCHI_DEFAULT_MODEL" => "served")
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
