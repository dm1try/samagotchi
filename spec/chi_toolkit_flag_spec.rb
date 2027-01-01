# frozen_string_literal: true

require "tmpdir"
require "json"
require "support/fake_provider_server"

# --toolkit NAME, --tool / --no-tool on a session-starting run: saved in the
# new session's file as given, and what its prompt declares. One example
# runs a real bin/chi; the rest fork it (ChiCli#fork_chi).
RSpec.describe "chi --toolkit" do
  it "is listed in --help, with --tool and --no-tool" do
    out, = fork_chi("--help")
    expect(out).to include("--toolkit NAME", "--tool NAME", "--no-tool NAME")
  end

  # One --non-interactive turn against a fake provider, forked or with
  # +spawn+ a real process: the request chi sent and the session file it saved.
  def chi_turn(*args, prompt: "hi", spawn: false)
    server = FakeProviderServer.start
    server.answer("ok")
    saved = nil
    Dir.mktmpdir do |dir|
      write_chat_host(dir, server)
      env = isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model")
      _out, err, status = run_or_fork_chi(*args, "--non-interactive", "-p", prompt, spawn: spawn, env: env, chdir: dir)
      raise "chi failed: #{err}" unless status.success?

      file = Dir.glob(File.join(dir, "state", "**", "*.json")).find { |path| File.basename(path, ".json").match?(/\A\h{8}-/) }
      saved = JSON.parse(File.read(file))
    end
    [server.chat_requests.first, saved]
  ensure
    server&.stop
  end

  it "saves the toolkit as given and declares only its tools" do
    request, saved = chi_turn("--toolkit", "lean", "--tool", "delegate", "--no-tool", "web_fetch", spawn: true)

    expect(saved["toolkit"]).to eq("name" => "lean", "add" => ["delegate"], "remove" => ["web_fetch"])
    expect(request.tool_names).to include("delegate")
    expect(request.tool_names).not_to include("list_sessions", "web_fetch")
    expect(request.message_text).to include("Not declared in this session (toolkit lean): register_reminder, cancel_reminder, " \
                              "list_reminders, schedule_task, list_schedules, cancel_schedule, list_sessions, list_projects, project_memory, send_note, ask_session, forward, delegate_result, objectives, plugin_reload. Search them with find_tools; " \
                              "call one with call_tool. Removed (toolkit lean): web_fetch. Only the user can load it " \
                              "(/toolkit add <name>).")
  end

  it "saves lean without the flag, and its prompt names the tools it doesn't declare" do
    request, saved = chi_turn

    expect(saved["toolkit"]).to eq("name" => "lean", "add" => [], "remove" => [])
    expect(saved["toolkit_origin"]).to eq("default")
    expect(request.tool_names).not_to include("list_sessions")
    expect(request.message_text).to include("Not declared in this session (toolkit lean): ")
  end

  it "declares every tool with --toolkit full, and the prompt has no not-loaded line" do
    request, saved = chi_turn("--toolkit", "full")

    expect(saved["toolkit"]).to eq("name" => "full", "add" => [], "remove" => [])
    expect(request.tool_names).to include("list_sessions")
    expect(request.message_text).not_to include("Not loaded", "Not declared in this session")
  end

  describe "--no-tool beside other flags" do
    it "leaves a value-taking flag's value alone, a --no-tool-looking prompt too" do
      request, saved = chi_turn("--model", "spec-model", "--no-tool", "web_fetch", prompt: "--no-tool=x is broken")
      expect(saved["toolkit"]).to eq("name" => "lean", "add" => [], "remove" => ["web_fetch"])
      expect(request.message_text).to include("--no-tool=x is broken")
    end

    it "refuses a missing name: nothing after it, a flag, or --" do
      [%w[--no-tool], %w[--no-tool --], %w[--no-tool --model x], ["--no-tool="]].each do |args|
        _out, err, status = fork_chi(*args)
        expect(status.exitstatus).to eq(1), "#{args.inspect}: #{err}"
        expect(err).to include("missing argument: --no-tool"), args.inspect
      end
    end
  end
end
