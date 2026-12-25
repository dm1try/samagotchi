# frozen_string_literal: true

require "tmpdir"
require "json"
require "support/fake_provider_server"

# --thinking LEVEL on a session-starting run: the session's own level
# (saved in its file), first in the order, above SAMAGOTCHI_THINKING_LEVEL.
# chi web's is a default for its workers instead (thinking.level). One
# example runs a real bin/chi; the rest fork it (ChiCli#fork_chi).
RSpec.describe "chi --thinking" do
  let(:off) { { "reasoning_effort" => "none", "chat_template_kwargs" => { "enable_thinking" => false } } }

  it "refuses a value that isn't a level" do
    _out, err, status = fork_chi("--thinking", "on", "--help")

    expect(status.exitstatus).not_to eq(0)
    expect(err).to include("--thinking on")
  end

  it "is listed in --help with its levels" do
    out, = fork_chi("--help")

    expect(out).to include("--thinking LEVEL")
    expect(out).to include("off|minimal|low|medium|high|xhigh|max|default")
  end

  # One --non-interactive turn against a fake provider, forked or with
  # +spawn+ a real process; returns the thinking fields of the request chi sent.
  def sent_thinking(*args, env: {}, saved: nil, spawn: false)
    server = FakeProviderServer.start
    server.answer("ok")
    Dir.mktmpdir do |dir|
      write_chat_host(dir, server)
      env = isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model").merge(env)
      _out, err, status = run_or_fork_chi(*args, "--non-interactive", "-p", "hi", spawn: spawn, env: env, chdir: dir)
      raise "chi failed: #{err}" unless status.success?

      files = Dir.glob(File.join(dir, "state", "**", "*.json")).select { |path| File.basename(path, ".json").match?(/\A\h{8}-/) }
      saved&.replace(files.map { |path| JSON.parse(File.read(path)) })
    end
    server.chat_requests.first.json.slice("reasoning_effort", "chat_template_kwargs")
  ensure
    server&.stop
  end

  it "turns thinking off for the run; without it the request says nothing about thinking" do
    expect(sent_thinking("--thinking", "off", spawn: true)).to eq(off)
    expect(sent_thinking).to eq({})
  end

  it "is the session's own level: saved in its file, and above the env" do
    saved = []
    expect(sent_thinking("--thinking", "low", env: { "SAMAGOTCHI_THINKING_LEVEL" => "off" }, saved: saved)).to eq("reasoning_effort" => "low")
    expect(saved.map { |data| data["thinking"] }).to eq(["low"])
  end

  it "leaves the session without a level of its own for default: the env's then holds" do
    saved = []
    expect(sent_thinking("--thinking", "default", env: { "SAMAGOTCHI_THINKING_LEVEL" => "off" }, saved: saved)).to eq(off)
    expect(saved.map { |data| data["thinking"] }).to eq([nil])
  end

  it "saves the flag on a --resume'd session at once, though no turn runs (-p /help, which saves nothing)" do
    server = FakeProviderServer.start
    server.answer("ok")
    Dir.mktmpdir do |dir|
      write_chat_host(dir, server)
      env = isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model")
      chi_run = ->(*args) { fork_chi(*args, env: env, chdir: dir) }
      chi_run.call("--non-interactive", "-p", "hi")
      path = Dir.glob(File.join(dir, "state", "**", "*.json")).find { |p| File.basename(p).match?(/\A\h{8}-/) }

      _out, err, status = chi_run.call("--resume", File.basename(path, ".json"), "--thinking", "high",
                                       "--non-interactive", "-p", "/help")
      expect(status).to be_success, err
      expect(JSON.parse(File.read(path))["thinking"]).to eq("high")
    end
  ensure
    server&.stop
  end
end
