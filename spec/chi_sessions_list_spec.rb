# frozen_string_literal: true

require "open3"
require "tmpdir"
require "json"
require "stringio"
require "spec_helper"
require "samagotchi/session"
require "samagotchi/owner_lock"
require "samagotchi/sessions_command"
require_relative "support/remote_backend"

# `chi sessions list` as the picker for `chi note` (an Automator dialog,
# a script): --live, --cwd, --format json|tsv. With none of them the output
# is what it always was. It lists the current git project's sessions
# (--scope=all: every project's), so chi runs from a folder in no repo
# unless a spec says otherwise: /work/app (the fixtures' folder) is in none.
# The examples call SessionsCommand in this process with that cwd and the
# env below (what bin/chi hands it); the ones marked "through bin/chi" run
# the real executable for the wiring: forked (ChiCli#fork_chi), chi note's
# a real one (its own command file).
RSpec.describe "chi sessions list" do
  let(:xdg_state) { Dir.mktmpdir("chi-sessions-list") }
  let(:state_dir) { Samagotchi::Session.default_state_dir(env: { "XDG_STATE_HOME" => xdg_state }) }
  # Not a test run itself (a CI runner sets CI): test sessions are hidden
  # from the pickers then.
  let(:env) { { "XDG_STATE_HOME" => xdg_state, "CI" => nil, "RACK_ENV" => nil, "SAMAGOTCHI_ENV" => nil } }
  let(:locks) { [] }

  let(:outside) { Dir.mktmpdir("chi-sessions-list-cwd") }

  after do
    locks.each(&:release)
    FileUtils.rm_rf(xdg_state)
    FileUtils.rm_rf(outside)
  end

  # `chi sessions list ARGS` in this process, run from +dir+.
  # @return [Array(String, String, Integer)] stdout, stderr, exit status
  def run_chi(*args, dir: outside)
    out = StringIO.new
    err = StringIO.new
    access = respond_to?(:backend_access) ? backend_access(state_dir) : nil
    code = with_env(env) { Dir.chdir(dir) { Samagotchi::SessionsCommand.new(["list", *args], stdout: out, stderr: err, access: access).run } }
    [out.string, err.string, code]
  end

  # The same through bin/chi, forked or with +spawn+ a real process.
  def bin_chi(*args, dir: outside, spawn: false)
    out, err, status = run_or_fork_chi(*args, spawn: spawn, env: env, chdir: dir)
    [out, err, status.exitstatus]
  end

  def make(prompt, cwd: "/work/app", live: false, test_run: false, owner: live ? "worker" : nil, parent_id: nil, scratch: false, last_turn: nil,
           status: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: cwd, parent_id: parent_id,
                                    now: next_stamp).tap do |s|
      s.last_prompt = prompt
      s.status = status if status
      s.test_run = test_run
      s.scratch = scratch
      s.last_turn = last_turn
      s.save(state_dir: state_dir, now: next_stamp)
      locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(s.id, state_dir: state_dir), kind: owner) if owner
    end
  end

  def save_context(session, used_tokens, window_tokens)
    dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "analytics.json"),
               JSON.generate("turn_records" => [{ "id" => "t1" }],
                             "context" => { "used_tokens" => used_tokens, "window_tokens" => window_tokens }))
  end

  def write_recap(session, text, title: nil)
    dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "recap.json"), JSON.generate({ text: text, title: title, covered: 2 }.compact))
  end

  # One line wherever the list runs (SessionRow#cli_line): the plain
  # listing, the --live/--cwd text and a remote's, from chi web's rows there.
  RemoteBackend.both(self) do
    it "prints the same lines as before with no new flags" do
      session = make("hello there")
      make("a test", test_run: true)

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to include("#{session.id}  idle      #{" " * 8}  #{Samagotchi::Session.load(session.id, state_dir: state_dir).updated_at}  hello there\n")
      expect(out).to include("  a test [test]\n")
      expect(out).to end_with("\n2 session(s) (sort=updated_at order=desc)\n")
    end

    it "reads a live idle worker's session as idle, as every other idle session" do
      live = make("hello there", live: true)

      [[], %w[--live], %w[--cwd /work], %w[--format text]].each do |args|
        out, err, status = run_chi(*args)
        expect(status).to eq(0), err
        expect(out).to match(/^#{live.id}  idle      /), "#{args.join(" ")}: #{out}"
      end
    end

    it "prints the same line in the plain and the --live text listings" do
      live = make("hello there", live: true)
      write_recap(live, "The user was fixing the login page. It works now.", title: "Login page fix")
      save_context(live, 1234, 10_000)

      line = ->(*args) { run_chi(*args).first.lines.find { |l| l.start_with?(live.id) } }
      expect(line.call).to end_with("ctx 12%   #{Samagotchi::Session.load(live.id, state_dir: state_dir).updated_at}  Login page fix\n")
      expect(line.call("--live")).to eq(line.call)
      expect(line.call("--cwd", "/work")).to eq(line.call)
    end

    it "lists test sessions marked [test] with no picker flags, as the plain listing does" do
      make("hello there")
      make("a test", test_run: true)

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to include("hello there\n")
      expect(out).to include("a test [test]\n")
    end

    it "keeps --sort and --order with --format json and --cwd" do
      first = make("first")
      second = make("second")

      newest_first = JSON.parse(run_chi("--format", "json").first).map { |row| row["id"] }
      expect(newest_first).to eq([second.id, first.id])
      oldest_first = JSON.parse(run_chi("--format", "json", "--order", "asc").first).map { |row| row["id"] }
      expect(oldest_first).to eq([first.id, second.id])
      out, = run_chi("--cwd", "/work", "--format", "tsv", "--sort", "created_at", "--order", "asc")
      expect(out.lines.map { |line| line.split("\t").first }).to eq([first.id, second.id])
    end

    it "shows a crashed worker's 'running' (no owner left) as idle, as chi web does, in the plain and the --cwd listings" do
      crashed = make("died mid-turn", status: Samagotchi::Session::STATUS_RUNNING)
      repl = make("one-shot turn", status: Samagotchi::Session::STATUS_RUNNING, owner: "tui")

      [[], %w[--cwd /work], %w[--format text]].each do |args|
        out, err, status = run_chi(*args)
        expect(status).to eq(0), err
        expect(out).to match(/^#{crashed.id}  idle      /), "#{args.join(" ")}: #{out}"
        expect(out).to match(/^#{repl.id}  running   /), "#{args.join(" ")}: #{out}"
      end
    end

    it "marks a session whose last turn a hook stopped with its name, and no other" do
      looped = make("kept repeating itself", last_turn: { "outcome" => "canceled", "cancel_reason" => "hook", "stopped_by" => "loop-guard" })
      other = make("stopped from the outside", last_turn: { "outcome" => "canceled", "cancel_reason" => "hook", "stopped_by" => "check-in" })
      plain = make("finished", last_turn: { "outcome" => "completed" })

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to match(/^#{looped.id} .*  kept repeating itself \[stopped by loop-guard\]\n/)
      expect(out).to match(/^#{other.id} .*  stopped from the outside \[stopped by check-in\]\n/)
      expect(out).to match(/^#{plain.id} .*  finished\n/)
    end

    it "marks it in the --live, --cwd and --format text listings too" do
      looped = make("kept repeating itself", live: true, owner: "worker",
                                             last_turn: { "outcome" => "canceled", "cancel_reason" => "hook", "stopped_by" => "loop-guard" })

      [%w[--cwd /work], %w[--format text], %w[--live]].each do |args|
        out, err, status = run_chi(*args)
        expect(status).to eq(0), err
        expect(out).to match(/^#{looped.id} .*  (app · )?kept repeating itself \[stopped by loop-guard\]\n/), "#{args.join(" ")}: #{out}"
      end
    end

    it "marks a chi scratch session [scratch]" do
      make("throwaway", scratch: true)

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to include("  throwaway [scratch]\n")
    end

    it "marks it in the --live, --cwd and --format text listings too; json has scratch" do
      scratch = make("throwaway", scratch: true, owner: "worker")
      plain = make("kept", live: true)

      [%w[--cwd /work], %w[--format text], %w[--live]].each do |args|
        out, err, status = run_chi(*args)
        expect(status).to eq(0), err
        expect(out).to match(/  (app · )?throwaway \[scratch\]\n/), "#{args.join(" ")}: #{out}"
        expect(out).to match(/  (app · )?kept\n/)
      end
      rows = JSON.parse(run_chi("--format", "json").first).to_h { |row| [row["id"], row["scratch"]] }
      expect(rows).to eq(scratch.id => true, plain.id => false)
    end

    it "shows how full the context was after the last turn, in the plain and the --live listings; json has ctx_pct" do
      counted = make("counted", live: true)
      save_context(counted, 1234, 10_000)
      scratch = make("throwaway", scratch: true)
      save_context(scratch, 500, 1000)
      unknown = make("no window yet")
      save_context(unknown, 500, nil)

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to include("#{counted.id}  idle      ctx 12%   ")
      expect(out).to match(/#{scratch.id}  idle      ctx 50%   .*  throwaway \[scratch\]\n/)
      expect(out).to include("#{unknown.id}  idle      #{" " * 8}  ")

      live_out, = run_chi("--live")
      expect(live_out).to include("#{counted.id}  idle      ctx 12%   ")

      json, = run_chi("--format", "json", "--scope=all")
      by_id = JSON.parse(json).to_h { |row| [row["id"], row["ctx_pct"]] }
      expect(by_id).to include(counted.id => 12.3, unknown.id => nil)
    end

    it "counts the fill against the session's llm_context budget when it is smaller than the window" do
      budgeted = make("counted", live: true)
      budgeted.llm_context = Samagotchi::LLMContextOverride.new(budget_tokens: 20_000)
      budgeted.save(state_dir: state_dir)
      save_context(budgeted, 12_340, 100_000)

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to include("#{budgeted.id}  idle      ctx 62%   ")

      json, = run_chi("--format", "json", "--scope=all")
      expect(JSON.parse(json).first["ctx_pct"]).to eq(61.7)
    end

    it "marks a delegated session with its parent, in the plain and the --live listings; json has parent_id (delegate false: no delegate tool started it)" do
      parent = make("the plan")
      child = make("count the specs", live: true, parent_id: parent.id)

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to include("#{child.id}  idle      #{" " * 8}  #{Samagotchi::Session.load(child.id, state_dir: state_dir).updated_at}  count the specs  ↳ #{parent.id[0, 8]}\n")
      expect(out).to match(/#{parent.id}  idle .* the plan\n/)

      out, _err, _status = run_chi("--live")
      expect(out).to include("#{child.id}  idle      #{" " * 8}  #{Samagotchi::Session.load(child.id, state_dir: state_dir).updated_at}  count the specs  ↳ #{parent.id[0, 8]}\n")

      out, _err, _status = run_chi("--format=json")
      by_id = JSON.parse(out).to_h { |row| [row["id"], row.values_at("parent_id", "delegate")] }
      expect(by_id).to eq(parent.id => [nil, false], child.id => [parent.id, false])
    end

    it "marks a chain's link with the session it continues, in the plain and the --live listings; json has continues" do
      previous = make("monday")
      today = make("tuesday", live: true).tap do |s|
        s.continues = previous.id
        s.save(state_dir: state_dir)
      end
      saved = Samagotchi::Session.load(today.id, state_dir: state_dir).updated_at

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to include("#{today.id}  idle      #{" " * 8}  #{saved}  tuesday  ↪ #{previous.id[0, 8]}\n")
      expect(out).to match(/#{previous.id}  idle .* monday\n/)

      out, _err, _status = run_chi("--live")
      expect(out).to include("#{today.id}  idle      #{" " * 8}  #{saved}  tuesday  ↪ #{previous.id[0, 8]}\n")

      out, _err, _status = run_chi("--format=json")
      expect(JSON.parse(out).to_h { |row| [row["id"], row["continues"]] }).to eq(previous.id => nil, today.id => previous.id)
    end

    it "marks a session waiting for an answer, in the plain and the --live listings; json has waiting" do
      asking = make("which file?", live: true)
      approving = make("run it", live: true)
      orphaned = make("crashed while asking")
      { asking => { "id" => "q1", "question" => "Which?" },
        approving => { "id" => "a1", "question" => "execute: x", "kind" => "approval" },
        orphaned => { "id" => "q9", "question" => "Gone?" } }.each do |session, pending|
        s = Samagotchi::Session.load(session.id, state_dir: state_dir)
        s.status = "running"
        s.pending_question = pending
        s.save(state_dir: state_dir)
      end

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to match(/^#{asking.id}  waiting  .* which file\?\n/)
      expect(out).to match(/^#{approving.id}  waiting  .* run it\n/)
      # A question a dead worker left in the file waits for no one, and its
      # "running" runs nothing: idle, as chi web shows it.
      expect(out).to match(/^#{orphaned.id}  idle  .* crashed while asking\n/)

      out, _err, _status = run_chi("--live")
      expect(out).to match(/^#{asking.id}  waiting  /)

      out, _err, _status = run_chi("--format", "json")
      by_id = JSON.parse(out).to_h { |row| [row["id"], row.values_at("waiting", "waiting_id")] }
      expect(by_id).to eq(asking.id => %w[question q1], approving.id => %w[approval a1], orphaned.id => [nil, nil])
    end

    it "says a delegate's approval waits in its parent's card too (the approval relay), plain and json" do
      child = make("push it", live: true)
      s = Samagotchi::Session.load(child.id, state_dir: state_dir)
      s.status = "running"
      s.pending_question = { "id" => "a1", "kind" => "approval", "question" => "execute: git push",
                             "relayed_to" => { "parent_id" => "p" * 36, "parent_short" => "pppppppp", "relay_id" => "r" } }
      s.save(state_dir: state_dir)

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to match(/^#{child.id}  waiting \(in parent pppppppp\)  .* push it\n/)
      out, _err, _status = run_chi("--live")
      expect(out).to match(/^#{child.id}  waiting \(in parent pppppppp\)  /)
      out, _err, _status = run_chi("--format", "json")
      expect(JSON.parse(out).first.values_at("waiting", "waiting_id", "relayed_to")).to eq(%w[approval a1 pppppppp])
    end

    it "shows a quoted message without its quote markers" do
      make("> answer:\n> the build failed\n\nsame bug?")

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to include("  answer: the build failed same bug?\n")
    end

    it "shows the first message of a session with no turn yet (chi send --new -m \"/model x\", the web start page)" do
      session = make(nil)
      session.first_preview = "/model box:gemma"
      session.save(state_dir: state_dir)

      out, err, status = run_chi

      expect(status).to eq(0), err
      expect(out).to include("#{session.id}  idle  ").and include("  /model box:gemma\n")
    end

    it "shows a saved recap's first sentence in place of the last prompt, in the text output only" do
      recapped = make("fix it", live: true)
      plain = make("hello there", live: true)
      write_recap(recapped, "The user was fixing the login page for the new theme, and the tests. It works now.")

      out, err, status = run_chi
      expect(status).to eq(0), err
      line = out.lines.find { |l| l.start_with?(recapped.id) }
      expect(line).to end_with("  Fixing the login page for the new theme, and the tests.\n")
      expect(out.lines.find { |l| l.start_with?(plain.id) }).to end_with("  hello there\n")

      live_out = run_chi("--live").first
      expect(live_out.lines.find { |l| l.start_with?(recapped.id) })
        .to end_with("  Fixing the login page for the new theme, and the tests.\n")
      expect(live_out.lines.find { |l| l.start_with?(plain.id) }).to end_with("  hello there\n")

      expect(run_chi("--live", "--format", "tsv").first).to include("#{recapped.id}\tapp · fix it\n")
      expect(JSON.parse(run_chi("--live", "--format", "json").first).find { |r| r["id"] == recapped.id })
        .to include("desc" => "app · fix it")
    end

    it "shows a session's title over its recap and its last prompt, plain, live, tsv and json" do
      titled = make("fix it", live: true)
      write_recap(titled, "The user was fixing the login page. It works now.")
      s = Samagotchi::Session.load(titled.id, state_dir: state_dir)
      s.title = "Login fix"
      s.save(state_dir: state_dir)

      expect(run_chi.first.lines.find { |l| l.start_with?(titled.id) }).to end_with("  Login fix\n")
      expect(run_chi("--live").first.lines.find { |l| l.start_with?(titled.id) }).to end_with("  Login fix\n")
      expect(run_chi("--live", "--format", "tsv").first).to include("#{titled.id}\tapp · Login fix\n")
      expect(JSON.parse(run_chi("--live", "--format", "json").first).find { |r| r["id"] == titled.id })
        .to include("desc" => "app · Login fix", "title" => "Login fix")
    end

    it "shows the recap's auto title over its first sentence in the plain listing, a title over both" do
      auto = make("fix it", live: true)
      write_recap(auto, "The user was fixing the login page. It works now.", title: "Login page fix")
      expect(run_chi.first.lines.find { |l| l.start_with?(auto.id) }).to end_with("  Login page fix\n")

      s = Samagotchi::Session.load(auto.id, state_dir: state_dir)
      s.title = "Login fix"
      s.save(state_dir: state_dir)
      expect(run_chi.first.lines.find { |l| l.start_with?(auto.id) }).to end_with("  Login fix\n")
    end

    # Remotely these are chi web's rows (GET /api/sessions/summaries), auto_title among them.
    it "shows the auto title in the --live text, a title over it; json has auto_title, tsv keeps desc" do
      auto = make("fix it", live: true)
      write_recap(auto, "The user was fixing the login page. It works now.", title: "Login page fix")

      expect(run_chi("--live").first.lines.find { |l| l.start_with?(auto.id) }).to end_with("  Login page fix\n")
      expect(run_chi("--live", "--format", "tsv").first).to include("#{auto.id}\tapp · fix it\n")
      expect(JSON.parse(run_chi("--live", "--format", "json").first).find { |r| r["id"] == auto.id })
        .to include("desc" => "app · fix it", "title" => nil, "auto_title" => "Login page fix", "recap" => "Fixing the login page.")

      s = Samagotchi::Session.load(auto.id, state_dir: state_dir)
      s.title = "Login fix"
      s.save(state_dir: state_dir)
      expect(run_chi("--live").first.lines.find { |l| l.start_with?(auto.id) }).to end_with("  Login fix\n")
    end

    it "cuts a long recap to 60 characters, as it does a prompt" do
      session = make("x")
      write_recap(session, "Checking #{"word " * 30}.")

      line = run_chi.first.lines.find { |l| l.start_with?(session.id) }
      expect(line.chomp.split("  ").last).to eq("Checking #{"word " * 30}"[0, 60])
    end

    it "--live --format tsv: id<TAB>description per live session, for choose from list + cut -f1" do
      live = make("fix the login page", live: true)
      make("stopped one")
      make("a live test", live: true, test_run: true)

      out, err, status = run_chi("--live", "--format", "tsv")

      expect(status).to eq(0), err
      expect(out).to eq("#{live.id}\tapp · fix the login page\n")
    end

    it "--live in a test run (SAMAGOTCHI_ENV=test) lists its test sessions, marked [test]" do
      live = make("a live test", live: true, test_run: true)

      out, err, status = run_chi("--live")
      expect(status).to eq(0), err
      expect(out).to eq("No sessions.\n")

      env["SAMAGOTCHI_ENV"] = "test"
      out, err, status = run_chi("--live")
      expect(status).to eq(0), err
      expect(out).to start_with("#{live.id}  idle      ")
      expect(out).to include("a live test [test]\n")
      expect(out).to end_with("\n1 session(s) (sort=updated_at order=desc)\n")
    end

    it "--format json: one object per session" do
      live = make("fix it", cwd: "/work/app", live: true)

      out, err, status = run_chi("--live", "--format=json", "--cwd", "/work")

      expect(status).to eq(0), err
      expect(JSON.parse(out)).to eq([{ "id" => live.id, "short_id" => live.id[0, 8], "desc" => "app · fix it", "title" => nil,
                                       "cwd" => "/work/app", "project" => nil, "updated_at" => Samagotchi::Session.load(live.id, state_dir: state_dir).updated_at,
                                       "live" => true, "busy" => false, "owner" => "worker", "recap" => nil, "auto_title" => nil, "parent_id" => nil, "continues" => nil, "delegate" => false,
                                       "archived" => false, "scratch" => false, "ctx_pct" => nil, "waiting" => nil,
                                       "waiting_id" => nil, "relayed_to" => nil, "stopped_by" => nil, "damaged" => nil,
                                       "model_name" => "gemma4", "model_alias" => nil, "running_tasks" => nil }])
    end

    it "prints a broken session (its messages file short) as damaged, with why, in the text and the json" do
      broken = with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") { make("broken work") }
      broken.messages << { role: "user", content: "hi" }
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") { broken.save(state_dir: state_dir, now: next_stamp) }
      generation = Dir[File.join(Samagotchi::Session.session_dir(broken.id, state_dir: state_dir), "messages-*.jsonl")].first
      File.truncate(generation, File.size(generation) - 2)
      words = "#{File.basename(generation)} holds #{File.size(generation)} of its #{File.size(generation) + 2} committed bytes"

      out, err, status = run_chi
      expect(status).to eq(0), err
      expect(out).to include("#{broken.id}  damaged: #{words}  ")
      out, err, status = run_chi("--format=json", "--cwd", "/work")
      expect(status).to eq(0), err
      expect(JSON.parse(out).map { |row| row.values_at("id", "damaged") }).to eq([[broken.id, words]])
    end

    it "--format json: each session's recap, its first sentence; the tsv lines don't change" do
      live = make("fix it", live: true)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(live.id, state_dir: state_dir))
      File.write(File.join(Samagotchi::Session.session_dir(live.id, state_dir: state_dir), "recap.json"),
                 JSON.generate(text: "We fixed the login. Then the tests.", covered: 2))

      expect(JSON.parse(run_chi("--live", "--format", "json").first).first).to include("recap" => "We fixed the login.")
      expect(run_chi("--live", "--format", "tsv").first).to eq("#{live.id}\tapp · fix it\n")
    end

    it "--format json: owner is worker, tui (a one-turn chi run) or null; the text and tsv lines don't change" do
      stopped = make("stopped")
      repl = make("in a repl", owner: "tui")
      live = make("live", live: true)

      out, err, status = run_chi("--format", "json")

      expect(status).to eq(0), err
      expect(JSON.parse(out).to_h { |row| [row["id"], row["owner"]] }).to eq(live.id => "worker", repl.id => "tui", stopped.id => nil)
      expect(run_chi("--format", "tsv").first.lines).to eq(["#{live.id}\tapp · live\n", "#{repl.id}\tapp · in a repl\n",
                                                            "#{stopped.id}\tapp · stopped\n"])
      expect(run_chi("--cwd", "/work").first).not_to include("tui", "worker")
    end

    it "prints an empty JSON array when nothing matches" do
      out, _err, status = run_chi("--live", "--format", "json")

      expect(status).to eq(0)
      expect(JSON.parse(out)).to eq([])
    end

    it "--live defaults to 10 sessions; --limit changes that" do
      12.times { |i| make("p#{i}", live: true) }

      expect(run_chi("--live", "--format", "tsv").first.lines.size).to eq(10)
      expect(run_chi("--live", "--format", "tsv", "--limit", "3").first.lines.size).to eq(3)
    end

    it "refuses an unknown format" do
      _out, err, status = run_chi("--format", "yaml")

      expect(status).to eq(2)
      expect(err).to include("--format text|json|tsv")
    end

    it "refuses a sort key or order Session.list doesn't take, before listing" do
      out, err, status = run_chi("--sort", "name")
      expect([out, status]).to eq(["", 2])
      expect(err).to include('unknown sort "name": use --sort created_at|updated_at')

      out, err, status = run_chi("--order", "up")
      expect([out, status]).to eq(["", 2])
      expect(err).to include('unknown order "up": use --order asc|desc')

      expect(run_chi("--sort", "created_at", "--order", "asc").last).to eq(0)
    end
  end

  it "lists the flags in the help, through bin/chi" do
    out, err, status = bin_chi("sessions", "--help")
    expect(status).to eq(0), err
    expect(out).to include("--live", "--cwd PATH", "--format text|json|tsv", "--scope=all")
  end

  it "lists the sessions in the state dir and refuses an unknown format (exit 2), through bin/chi" do
    session = make("hello there")

    out, err, status = bin_chi("sessions", "list")
    expect(status).to eq(0), err
    expect(out).to start_with("#{session.id}  idle  ").and end_with("  hello there\n\n1 session(s) (sort=updated_at order=desc)\n")
    _out, err, status = bin_chi("sessions", "list", "--format", "yaml")
    expect([status, err]).to match([2, a_string_including("--format text|json|tsv")])
  end

  describe "the project scope" do
    def git(*args)
      out, status = Open3.capture2e("git", "-c", "user.name=x", "-c", "user.email=x@x",
                                    "-c", "init.defaultBranch=main", *args)
      raise "git #{args.join(" ")} failed: #{out}" unless status.success?
    end

    let(:root) { File.realpath(outside) }
    let(:alpha) do
      File.join(root, "alpha").tap do |dir|
        git("init", "-q", dir)
        git("-C", dir, "commit", "-q", "--allow-empty", "-m", "i")
      end
    end
    let(:worktree) { File.join(root, "alpha-wt").tap { |dir| git("-C", alpha, "worktree", "add", "-q", "-b", "wt", dir) } }
    let(:beta) { File.join(root, "beta").tap { |dir| git("init", "-q", dir) } }
    let!(:sessions) do
      { a: make("in alpha", cwd: alpha, live: true), wt: make("in the worktree", cwd: worktree),
        b: make("in beta", cwd: beta, live: true), plain: make("plain", cwd: "/work/app") }
    end

    def ids(out) = out.lines.filter_map { |line| line[/\A[0-9a-f-]{36}/] }

    it "lists this project's sessions from the repo or its worktree, and says so in the footer" do
      [alpha, worktree, File.join(alpha, ".git", "..")].each do |dir|
        out, err, status = run_chi(dir: dir)

        expect(status).to eq(0), err
        expect(ids(out)).to eq([sessions[:wt].id, sessions[:a].id])
        expect(out).to end_with("\n2 session(s) in alpha (--scope=all: every project)\n")
      end
    end

    it "--scope=all (either form) and a folder in no repo list every session, with the old footer" do
      [run_chi("--scope=all", dir: alpha), run_chi("--scope", "all", dir: alpha), run_chi].each do |out, err, _|
        expect(ids(out).size).to eq(4), err
        expect(out).to end_with("\n4 session(s) (sort=updated_at order=desc)\n")
      end
    end

    it "scopes --live and --format too; --cwd replaces the project; json has the project" do
      expect(run_chi("--live", "--format", "tsv", dir: alpha).first.lines.map { |l| l.split("\t").first }).to eq([sessions[:a].id])
      expect(run_chi("--live", "--format", "tsv", "--scope=all", dir: alpha).first.lines.size).to eq(2)
      expect(run_chi("--live", dir: alpha).first).to end_with("\n1 session(s) in alpha (--scope=all: every project)\n")
      expect(ids(run_chi("--cwd", beta, dir: alpha).first)).to eq([sessions[:b].id])

      rows = JSON.parse(run_chi("--format", "json", "--scope=all", dir: alpha).first)
      expect(rows.to_h { |row| [row["id"], row["project"]] })
        .to eq(sessions[:a].id => alpha, sessions[:wt].id => alpha, sessions[:b].id => beta, sessions[:plain].id => nil)
    end

    it "shows the recap in the project's listing too" do
      write_recap(sessions[:a], "The user and assistant explored the alpha repo.")

      expect(run_chi(dir: alpha).first).to include("#{sessions[:a].id}  ", "  Explored the alpha repo.\n")
    end

    it "says so when the project has no sessions yet" do
      empty = File.join(root, "gamma").tap { |dir| git("init", "-q", dir) }

      expect(run_chi(dir: empty).first).to eq("0 session(s) in gamma (--scope=all: every project)\n")
    end

    it "refuses an unknown scope" do
      _out, err, status = run_chi("--scope=mine", dir: alpha)

      expect(status).to eq(2)
      expect(err).to include("--scope=project|all")
    end

    it "leaves chi note --all global: every live session, whichever project chi runs in" do
      _out, err, status = bin_chi("note", "--all", "-m", "heads up", dir: alpha, spawn: true)

      expect(status).to eq(0), err
      notes = %i[a b].map do |key|
        Dir.glob(File.join(Samagotchi::Session.session_dir(sessions[key].id, state_dir: state_dir), "notes", "*.json")).size
      end
      expect(notes).to eq([1, 1])
    end
  end
end
