# frozen_string_literal: true

require "json"
require "samagotchi/llm/native_tool_normalizer"
require "samagotchi/testing/rspec"

# The loop-guard plugin (lib/samagotchi/bundles/loop-guard) replayed over
# the turn that looped in session b7089279: the model ran
# `find . -name 'config.yml'` 10 times, with other calls between. Each
# call is built by the normalizer from the session's {name, arguments}, so
# the key sees the real call shape, and goes through a real Guardrails::Gate
# (the bundle test kit's tool_call).
RSpec.describe "The loop-guard plugin, replayed", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:fixture) { JSON.parse(File.read(File.expand_path("fixtures/b7089279_calls.json", __dir__))) }
  let(:looping) { fixture["turns"][0] }
  let(:calm) { fixture["turns"][1] }
  let(:tool_call) { Struct.new(:name, :arguments) }
  # [message, reason] per stop_turn: the call the turn stopped at.
  let(:stops) { [] }
  let(:known_names_at_66) { ->(entry) { "near miss of samagotchi" if entry["message"] == 66 } }

  # The plugin as chi loads it.
  def plugin(settings = {}) = load_bundle(bundle_dir, settings: settings)

  # Replays a turn: before_turn, then before/after_tool_call per call, as
  # ToolRunner does. A call the block marks denies first (known-names at
  # priority 50). Stops at a stop_turn, as the turn would.
  # @return [Array<Hash>] {message:, verdict:} per call run
  def replay(bundle, turn, prior_deny: ->(_call) {})
    @bundle = bundle
    bundle.fire(:before_turn, prompt: turn["prompt"])
    turn["calls"].each_with_object([]) do |entry, seen|
      call = Samagotchi::LLM::NativeToolNormalizer.normalize(tool_call.new(entry["name"], entry["arguments"]))
      verdict = Samagotchi::Testing::Verdict.new(call: call)
      if (reason = prior_deny.call(entry))
        verdict.deny!(reason, source: "hook known_names, bundle known-names")
      end
      before = bundle.stops.size
      bundle.tool_call(call, verdict: verdict)
      stopped = bundle.stops.size > before
      stops << [entry["message"], bundle.stops.last.reason] if stopped
      output = verdict.deny? ? "[#{call[:name]}] Error: #{verdict.deny_text}" : entry["output"]
      status = verdict.deny? ? "blocked" : entry.fetch("status", "ok")
      bundle.fire(:after_tool_call, tool: call[:name], output: output, status: status, call: call)
      seen << { message: entry["message"], verdict: verdict }
      break seen if stopped
    end
  end

  # What the last replayed plugin said: notices as [text, level], its cards.
  def notices = @bundle.notices.map { |notice| [notice.text, notice.level] }
  def cards = @bundle.cards

  def by_guard(seen) = seen.select { |s| s[:verdict].deny? && s[:verdict].source == "bundle loop-guard" }.map { |s| s[:message] }

  it "denies the 3rd identical find (message 48) with advice, no flapping, and stops the turn at the 4th deny (56)" do
    seen = replay(plugin, looping, prior_deny: known_names_at_66)

    expect(by_guard(seen)).to eq([48, 50, 54, 56])
    first = seen.find { |s| s[:message] == 48 }[:verdict]
    expect(first.rule).to be_nil
    expect(first.deny_text).to eq(
      "denied by guardrail (bundle loop-guard): repeated call. The user was not asked. " \
      "You already ran this exact call 2 times this turn and it returned the same result each time (exit: 0). " \
      "Don't repeat it. Try a different approach, or tell the user what you're stuck on."
    )
    expect(stops).to eq([[56, "the model kept repeating the same calls"]])
    expect(seen.last[:message]).to eq(56)
    expect(notices).to eq([["loop: execute find . -name 'config.yml' 2>/dev/null repeated, denied", :warn]])
    expect(cards.size).to eq(1)
    expect(cards.first).to include(title: "loop-guard stopped the turn", level: :warn)
    expect(cards.first[:body]).to include("- `execute find . -name 'config.yml' 2>/dev/null`: 6 times, the same result each time (exit: 0)")
    expect(cards.first[:body]).not_to include("ls -la")
  end

  it "keeps denying every later repeat without a stop, and a known-names deny (message 66) is no result" do
    seen = replay(plugin("stop_after" => 100), looping, prior_deny: known_names_at_66)

    expect(by_guard(seen)).to eq([48, 50, 54, 56, 60, 62, 68, 70])
    expect(seen.find { |s| s[:message] == 66 }[:verdict].source).to eq("hook known_names, bundle known-names")
    expect(stops).to be_empty
  end

  it "records no result for another voter's deny, so it neither passes the next repeat nor counts as one" do
    find = looping["calls"].first
    turn = { "prompt" => "x", "calls" => [find, find, find.merge("message" => 1), find] }
    seen = replay(plugin, turn, prior_deny: ->(entry) { "rule says no" if entry["message"] == 1 })

    expect(seen.map { |s| s[:verdict].source }).to eq([nil, nil, "hook known_names, bundle known-names", "bundle loop-guard"])

    denied = looping["calls"].find { |c| c["message"] == 66 }
    seen = replay(plugin, { "prompt" => "y", "calls" => [denied] * 4 }, prior_deny: ->(_) { "near miss" })
    expect(by_guard(seen)).to be_empty
  end

  it "only warns in notify mode, once per call" do
    seen = replay(plugin("mode" => "notify"), looping, prior_deny: known_names_at_66)

    expect(by_guard(seen)).to be_empty
    expect(stops).to be_empty
    expect(notices).to eq([["loop: execute find . -name 'config.yml' 2>/dev/null repeated 2 times with the same result", :warn]])
  end

  it "denies nothing in the next turn, which did not loop, and resets at before_turn" do
    hooks = plugin
    replay(hooks, looping, prior_deny: known_names_at_66)
    seen = replay(hooks, calm)

    expect(seen.map { |s| s[:message] }).to eq([74, 76, 78, 80, 82, 84, 86])
    expect(by_guard(seen)).to be_empty
  end

  it "lets the ignored polling tools repeat freely" do
    wait = { "message" => 1, "name" => "task_wait", "arguments" => { "task_id" => "t1" }, "output" => "[task_wait]\nrunning" }
    seen = replay(plugin, { "prompt" => "x", "calls" => [wait] * 6 })
    expect(by_guard(seen)).to be_empty

    seen = replay(plugin("ignore_tools" => []), { "prompt" => "x", "calls" => [wait] * 3 })
    expect(by_guard(seen)).to eq([1])
  end

  it "keys by the arguments with whitespace collapsed, and a new result lets the call run again" do
    a = { "message" => 1, "name" => "execute", "arguments" => { "command" => "git  status " }, "output" => "[execute]\nclean" }
    b = a.merge("message" => 2, "arguments" => { "command" => "git status" })
    changed = a.merge("message" => 3, "output" => "[execute]\nstdout:\ndirty")
    seen = replay(plugin, { "prompt" => "x", "calls" => [a, b, a] })
    expect(seen.map { |s| s[:verdict].deny? }).to eq([false, false, true])

    seen = replay(plugin, { "prompt" => "x", "calls" => [a, changed, b] })
    expect(seen.map { |s| s[:verdict].deny? }).to eq([false, false, false])
  end

  # An edit by line numbers answers the same whatever the new text is.
  it "takes an edit that differs only in its indentation for another edit" do
    steps = [2, 6, 4].flat_map do |spaces|
      [["edit", { "path" => "a.py", "start_line" => 2, "end_line" => 2, "new_text" => "#{" " * spaces}return x" },
        "Edited a.py: replaced lines 2-2 (1 lines) with 1 lines"],
       ["execute", { "command" => "python3 a.py" }, "exit: 1\nstderr:\nIndentationError: unexpected indent"]]
    end
    calls = steps.map.with_index(1) do |(name, arguments, output), i|
      { "message" => i, "name" => name, "arguments" => arguments, "output" => "[#{name}]\n#{output}" }
    end
    expect(by_guard(replay(plugin, { "prompt" => "x", "calls" => calls }))).to be_empty
    expect(by_guard(replay(plugin, { "prompt" => "x", "calls" => [calls[0]] * 3 }))).to eq([1])
  end

  it "compares a command of several lines with its whitespace: a script or a file's text may be in it" do
    script = ->(indent) { { "command" => "cat > a.py <<'EOF'\nif x:\n#{indent}y()\nEOF" } }
    expect(third_denied?("execute", script.call("  "), script.call("    "))).to be(false)
    expect(third_denied?("execute", script.call("  "), script.call("  "))).to be(true)
    expect(third_denied?("execute", { "command" => "rake  lint" }, { "command" => "rake lint\n" })).to be(true)
  end

  # Whether the third call is denied, after two runs of the first one with
  # the same result; each is a tool and its arguments, as the model gives them.
  def third_denied?(name, first, third)
    calls = [first, first, third].map.with_index do |arguments, i|
      { "message" => i, "name" => name, "arguments" => arguments, "output" => "[#{name}]\nok" }
    end
    @guard ||= plugin("ignore_tools" => []) # one load; each replay is a new turn
    replay(@guard, { "prompt" => "x", "calls" => calls }).last[:verdict].deny?
  end

  # Per tool: a call, and arguments that make it another call.
  {
    "memory_write" => [{ "name" => "notes", "scope" => "project", "content" => "text", "description" => "one" },
                       { "description" => "two" }, { "current_model_only" => true }, { "remove" => true }],
    "task_wait" => [{ "id" => "t1" }, { "timeout" => 5 }, { "tail_lines" => 50 }, { "done_pattern" => "done" }],
    "register_reminder" => [{ "name" => "r", "description" => "one", "interval_minutes" => 5 },
                            { "description" => "two" }, { "interval_minutes" => 10 }],
    "schedule_task" => [{ "prompt" => "check", "every" => "1h" },
                        { "every" => "2h" }, { "title" => "t" }, { "weekday" => 1 }, { "time" => "09:00" },
                        { "date" => "2026-11-20T09:00" }, { "mode" => "same" }, { "keep_links" => 2 }],
    "list_schedules" => [{}, { "all" => true }, { "include_disabled" => true }],
    "cancel_schedule" => [{ "name" => "s" }, { "all" => true }],
    "send_note" => [{ "session" => "a1", "text" => "hi" }, { "session" => "b2" }],
    "ask_session" => [{ "session" => "a1", "question" => "why?" }, { "session" => "b2" }, { "token" => "w1" }],
    "context_read" => [{ "name" => "log" }, { "offset" => 50 }, { "limit" => 10 }],
    "delegate" => [{ "task" => "look" }, { "model" => "m" }, { "session" => "a1" }, { "toolkit" => "lean" },
                   { "wait" => false }, { "timeout" => 5 }],
    "delegate_result" => [{}, { "session" => "a1" }, { "timeout" => 5 }],
    "ask_user_question" => [{ "question" => "Which?", "options" => %w[a b] },
                            { "options" => %w[a c] }, { "header" => "h" }, { "multi_select" => true }, { "allow_freeform" => true }],
    "objectives" => [{ "action" => "move", "id" => "O1", "note" => "built" },
                     { "action" => "propose" }, { "id" => "O2" }, { "evidence" => "abc" }, { "state" => "done" },
                     { "change" => "add" }, { "text" => "new" }],
    "plugin_reload" => [{ "bundle" => "b" }, { "from" => "/x" }, { "back" => true }, { "to" => "ab" }, { "out" => true }],
    "forget_outputs" => [{ "ids" => ["t1"], "note" => "n" }, { "ids" => ["t2"] }, { "keep" => ["t1:1-2"] }, { "restore" => ["t3"] },
                         { "steps" => ["t4"] }, { "list" => "true" }, { "dry_run" => true }]
  }.each do |name, (arguments, *others)|
    it "compares every argument of #{name}" do
      expect(third_denied?(name, arguments, arguments)).to be(true)
      others.each { |other| expect(third_denied?(name, arguments, arguments.merge(other))).to be(false), other.inspect }
    end
  end

  it "counts executes that differ only in their description as repeats" do
    expect(third_denied?("execute", { "command" => "ls", "description" => "List" }, { "command" => "ls", "description" => "Look again" })).to be(true)
  end

  it "counts a call as the same one however the model reached the tool" do
    bundle = plugin
    bundle.fire(:before_turn, prompt: "x")
    denied = [{}, { called_as: "bash" }, { via: "call_tool" }].map do |reached|
      call = { name: "execute", content: "ls", path: nil, scope: nil }.merge(reached)
      verdict = Samagotchi::Testing::Verdict.new(call: call)
      bundle.tool_call(call, verdict: verdict)
      bundle.fire(:after_tool_call, tool: "execute", output: "[execute]\nok") unless verdict.deny?
      verdict.deny?
    end
    expect(denied).to eq([false, false, true])
  end

  it "shows a call by its main arguments only, as the notice always did" do
    write = { "name" => "notes", "scope" => "project", "content" => "text", "description" => "one", "current_model_only" => true }
    expect(third_denied?("memory_write", write, write)).to be(true)
    expect(notices).to eq([["loop: memory_write text notes project repeated, denied", :warn]])
  end

  # What a file change forgets: each step is a tool, its arguments and how it
  # ended; every tool returns the same text each time.
  describe "after a file change" do
    let(:guard) { plugin }
    let(:cwd) { guard.recorder[:cwd] }
    let(:memories) { guard.ctx.project.memories_dir }
    let(:lint) { ["execute", { "command" => "rake lint" }] }
    let(:read) { ["read", { "path" => "a.rb" }] }
    let(:edit) { ["edit", { "path" => "a.rb", "old_text" => "x", "new_text" => "y" }] }
    let(:recall) { ["memory_read", { "name" => "notes", "scope" => "project" }] }
    # A debug line put in, and taken out again.
    let(:add) { ["edit", { "path" => "a.rb", "old_text" => "x", "new_text" => "x\nwarn 1" }] }
    let(:remove) { ["edit", { "path" => "a.rb", "old_text" => "x\nwarn 1", "new_text" => "x" }] }

    # @return [Array<Integer>] the steps loop-guard denied, counted from 1
    def denied(*steps, **options)
      calls = steps.map.with_index(1) do |(name, arguments, status), i|
        { "message" => i, "name" => name, "arguments" => arguments, "status" => status || "ok", "output" => "[#{name}]\nsame" }
      end
      by_guard(replay(guard, { "prompt" => "x", "calls" => calls }, **options))
    end

    def edit_of(path) = ["edit", { "path" => path, "old_text" => "x", "new_text" => "y" }]
    def note(name, scope = "project", **more) = ["memory_write", { "name" => name, "scope" => scope, "content" => "new" }.merge(more.transform_keys(&:to_s))]

    # A note's file, as the memory tools keep it.
    def note_file(name, dir = memories)
      FileUtils.mkdir_p(dir)
      File.join(dir, "#{name}.md").tap { |path| File.write(path, "text") }
    end

    it "lets the file be read again, by any spelling of its path" do
      File.write(File.join(cwd, "a.rb"), "x")
      File.symlink(cwd, File.join(cwd, "link"))

      expect(denied(read, read, edit, read)).to be_empty
      expect(denied(read, read, edit_of(File.join(cwd, "a.rb")), read)).to be_empty
      expect(denied(read, read, edit_of("lib/../a.rb"), read)).to be_empty
      expect(denied(read, read, edit_of("link/a.rb"), read)).to be_empty
      expect(denied(read, read, ["write", { "path" => "./a.rb", "content" => "y" }], read)).to be_empty
    end

    it "lets every command run again" do
      expect(denied(lint, lint, edit, lint)).to be_empty
      expect(denied(lint, lint, note("notes"), lint)).to be_empty
    end

    it "lets a memory be read again, changed by its name or by its file" do
      path = note_file("notes")
      bare = ["memory_read", { "name" => "notes" }]
      several = ["memory_read", { "name" => "other, notes" }]

      [recall, bare, several].each do |again|
        expect(denied(again, again, edit_of(path), again)).to be_empty
        expect(denied(again, again, note("notes"), again)).to be_empty
        expect(denied(again, again, note("notes", current_model_only: true), again)).to be_empty
      end
      by_path = ["read", { "path" => path }]
      expect(denied(by_path, by_path, note("notes"), by_path)).to be_empty
      expect(denied(recall, recall, edit_of(note_file("notes.some-model")), recall)).to be_empty
    end

    it "lets a memory index be read again after any change in its folder" do
      index = ["memory_read", { "name" => "index", "scope" => "project" }]
      listing = ["memory_read", {}]

      [index, listing].each do |again|
        expect(denied(again, again, note("notes"), again)).to be_empty
        expect(denied(again, again, edit_of(note_file("notes")), again)).to be_empty
      end
      expect(denied(index, index, note("notes", "system"), index)).to eq([4])
    end

    it "still denies the read of another file or memory" do
      other = note_file("other")

      expect(denied(read, read, edit_of("b.rb"), read)).to eq([4])
      expect(denied(read, read, note("notes"), read)).to eq([4])
      expect(denied(recall, recall, edit_of(other), recall)).to eq([4])
      expect(denied(recall, recall, note("other"), recall)).to eq([4])
      expect(denied(recall, recall, note("notes", "system"), recall)).to eq([4])
    end

    it "forgets nothing for a change that failed or was denied" do
      expect(denied(read, read, [*edit, "error"], read)).to eq([4])
      expect(denied(lint, lint, [*edit, "error"], lint)).to eq([4])
      expect(denied(read, read, edit, read, prior_deny: ->(entry) { "rule says no" if entry["name"] == "edit" })).to eq([4])
      expect(denied(edit, edit, read, read, edit, read)).to eq([5, 6])
    end

    it "takes no command for a change, and keeps the counts of every other tool" do
      expect(denied(read, read, ["execute", { "command" => "sed -i s/x/y/ a.rb" }], read)).to eq([4])
      fetch = ["web_fetch", { "url" => "http://localhost/a" }]
      expect(denied(fetch, fetch, edit, fetch)).to eq([4])
    end

    it "catches the same change made again and again" do
      expect(denied(edit, edit, edit)).to eq([3])
      expect(denied(note("notes"), note("notes"), note("notes"))).to eq([3])
      expect(denied(edit, lint, edit, lint, edit, lint, lint)).to eq([5, 7])
    end

    def new_edit(number) = ["edit", { "path" => "b.rb", "old_text" => "b#{number}", "new_text" => "c#{number}" }]

    it "takes a new edit for progress: a debug line put in and taken out again between fixes is no loop" do
      rounds = Array.new(6) { |i| [add, lint, remove, lint, new_edit(i), lint] }
      expect(denied(*rounds.flatten(1))).to be_empty

      writes = Array.new(6) { |i| [add, lint, remove, lint, ["write", { "path" => "b.rb", "content" => "v#{i}" }]] }
      expect(denied(*writes.flatten(1))).to be_empty
    end

    it "still stops edits that only undo each other" do
      expect(denied(*([add, lint, remove, lint] * 5))).to eq([11, 13, 14, 15])
      expect(stops.last.first).to eq(15)
      expect(denied(*([add, remove] * 6))).to eq([6, 7, 8, 9])
      expect(stops.last.first).to eq(9)
      expect(denied(*([edit_of("a.rb"), edit_of("b.rb"), edit_of("c.rb")] * 5))).to eq([9, 10, 11, 12])
    end

    it "still stops the same insert, and an edit that keeps failing" do
      insert = ["edit", { "path" => "a.rb", "start_line" => 2, "new_text" => "warn 1" }]
      expect(denied(*([insert] * 6))).to eq([3, 4, 5, 6])
      expect(denied(*([[*edit, "error"]] * 6))).to eq([3, 4, 5, 6])
    end

    it "takes neither a new note, an edit that changes nothing, nor a failed one for progress" do
      no_op = ->(i) { ["edit", { "path" => "b.rb", "old_text" => "b#{i}", "new_text" => "b#{i}" }] }
      [->(i) { note("try#{i}") }, no_op, ->(i) { [*new_edit(i), "error"] }].each do |other|
        expect(denied(*Array.new(7) { |i| [edit, other.call(i)] }.flatten(1))).to eq([5, 7, 9, 11])
      end
    end

    it "keeps the turn's denies over a new edit, and forgets in the next turn which edits were new" do
      expect(denied(edit, edit, edit, edit, edit, new_edit(1), edit, edit, edit)).to eq([3, 4, 5, 9])
      expect(stops.last.first).to eq(9)
      expect(denied(edit, edit, new_edit(1), edit)).to be_empty
    end

    it "tells the model that a denied change was not made, and says nothing of it for another call" do
      deny_text = lambda do |step|
        calls = Array.new(3) { { "message" => 1, "name" => step[0], "arguments" => step[1], "output" => "[#{step[0]}]\nsame" } }
        replay(guard, { "prompt" => "x", "calls" => calls }).last[:verdict].deny_text
      end
      [edit, ["write", { "path" => "a.rb", "content" => "y" }], note("notes")].each do |change|
        expect(deny_text.call(change)).to include("repeated call. The user was not asked.")
          .and include("(same). This call was not run, so it changed nothing. Don't repeat it.")
      end
      expect(deny_text.call(lint)).not_to include("changed nothing")
    end

    it "catches a new loop at the normal count, with a new notice" do
      expect(denied(lint, lint, lint, edit, lint, lint, lint)).to eq([3, 7])
      expect(notices).to eq([["loop: execute rake lint repeated, denied", :warn]] * 2)
    end

    it "keeps the turn's denies, and the stop card counts from the change" do
      expect(denied(lint, lint, lint, lint, lint, edit, lint, lint, lint, lint)).to eq([3, 4, 5, 9])
      expect(stops).to eq([[9, "the model kept repeating the same calls"]])
      expect(cards.last[:body]).to include("- `execute rake lint`: 3 times, the same result each time (same)")
    end
  end
end
