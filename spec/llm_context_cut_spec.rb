# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/llm_context_cut"

RSpec.describe Samagotchi::LLMContextCut do
  def call(id, name, args) = { id: id, name: name, arguments: args }

  def step(n, name = "execute", args = {}, output: nil, tool_id: "t#{n}")
    output ||= "#{"x" * 4000}\nexit: 0"
    [{ role: "model", content: "", tool_calls: [call("c#{n}", name, args)] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: [tool_id] }]
  end

  def conversation(steps: 8, size: 4000)
    [{ role: "system", content: "system" }, { role: "user", content: "go" },
     *(1..steps).flat_map { |n| step(n, output: "#{"x" * size}\nexit: 0") },
     { role: "model", content: "done" }]
  end

  def replace_step(entries, n, name, args, output)
    replacement = step(n, name, args, output: output)
    entries[2 + ((n - 1) * 2), 2] = replacement
    entries
  end

  # Where a run's whole text would be saved (the real path comes from ToolOutputFiles).
  def file = ->(run) { "/s/cut/#{run.ref.id}.txt" }

  def plan(entries, limit: 1000, size: 1_000_000, refused: false, pinned: Set.new, protect_steps: 0, running_tasks: [],
           file: self.file)
    described_class.plan(entries, limit: limit, size: size, refused: refused, pinned: pinned, protect_steps: protect_steps,
                         running_tasks: running_tasks, root: "/work/shop", file: file)
  end

  describe ".limit" do
    def limit(window, budget = nil) = described_class.limit(window: window, budget: budget)&.then { |found| [found.tokens, found.why] }

    it "leaves the answer a fifth of the window, 32,768 tokens at most" do
      expect(limit(32_768)).to eq([26_214, :window])
      expect(limit(131_072)).to eq([104_858, :window])
      expect(limit(262_144)).to eq([229_376, :window])
      expect(limit(524_288)).to eq([491_520, :window])
    end

    it "is the budget itself when that is smaller, and the window's limit for a budget inside the room or over the window" do
      expect(limit(262_144, 200_000)).to eq([200_000, :budget])
      expect(limit(262_144, 240_000)).to eq([229_376, :window])
      expect(limit(32_768, 100_000)).to eq([26_214, :window])
    end

    it "is the budget with an unknown window, and none without either" do
      expect(limit(nil, 200_000)).to eq([200_000, :budget])
      expect(limit(nil)).to be_nil
    end
  end

  describe "the never-cut table" do
    it "keeps memory_read and find_tools outputs" do
      %w[memory_read find_tools].each do |name|
        entries = replace_step(conversation, 1, name, {}, "rules " * 1000)
        result = plan(entries)
        expect(result.outputs.map(&:id)).not_to include("t1")
        expect(result.protected[:keep_tool]).to eq(1)
      end
    end

    it "keeps the user's answer to a question" do
      entries = replace_step(conversation, 1, "ask_user_question", {}, "{\"selected\":[\"yes\"]}\n#{"x" * 4000}")
      result = plan(entries)
      expect(result.outputs.map(&:id)).not_to include("t1")
      expect(result.protected[:user_answer]).to eq(1)
    end

    it "keeps pinned outputs" do
      result = plan(conversation, pinned: Set["t1"])
      expect(result.outputs.map(&:id)).not_to include("t1")
      expect(result.protected[:pinned]).to eq(1)
    end

    it "keeps reads of files edited in the protected steps" do
      entries = conversation
      replace_step(entries, 1, "read", { "path" => "/work/shop/lib/a.rb" }, "a" * 4000)
      replace_step(entries, 8, "edit", { "path" => "/work/shop/lib/a.rb", "old_text" => "a", "new_text" => "b" }, "edited")
      result = plan(entries, protect_steps: 3)
      expect(result.outputs.map(&:id)).not_to include("t1")
      expect(result.protected[:protected_read]).to eq(1)
    end

    it "keeps an output that already holds an edit, so one cut before too" do
      entries = conversation
      edit = Samagotchi::LLMContextEdit.new(id: "t1", kind: :stale, note: "old", by: "chi",
                                            staged_at: "2026-01-01T00:00:00Z", applied_at: "2026-01-01T00:00:00Z")
      Samagotchi::LLMContextEdit.store(entries[3], edit)
      result = plan(entries)
      expect(result.outputs.map(&:id)).not_to include("t1")
      expect(result.protected[:already_edited]).to eq(1)
    end

    it "keeps an output with images, a read's too" do
      %w[web_fetch read].each do |name|
        entries = replace_step(conversation, 1, name, { "path" => "/work/shop/a.png" }, "a" * 4000)
        entries[3][:images] = ["image"]
        entries[3][:image_counts] = [1]
        result = plan(entries)
        expect(result.outputs.map(&:id)).not_to include("t1")
        expect(result.protected[:images]).to eq(1)
      end
    end

    it "keeps an output whose text has no file to go to, and cuts a read, which can be read again" do
      entries = replace_step(conversation, 1, "read", { "path" => "/work/shop/lib/a.rb" }, "a" * 4000)
      result = plan(entries, file: ->(_run) {})
      expect(result.outputs.map(&:id)).to eq(["t1"])
      expect(result.protected[:no_file]).to eq(2)
      expect(plan(entries, file: nil)).to eq(result)
    end

    it "keeps derived ids and outputs that cannot be paired or split" do
      derived = conversation
      derived[3].delete(:tool_ids)
      result = plan(derived)
      expect(result.protected[:derived]).to eq(1)
      expect(result.outputs.map(&:id)).not_to include("e3.1")

      unpairable = conversation
      unpairable[3][:content] = "no tool lead"
      result = plan(unpairable)
      expect(result.protected[:unpairable]).to eq(1)
      expect(result.outputs.map(&:id)).not_to include("t1")
    end

    it "keeps an output naming a task that is still running anywhere in its text" do
      entries = replace_step(conversation, 1, "execute", { "command" => "long job" },
                             "task_list shows task-1\n#{"x" * 4000}")
      result = plan(entries, running_tasks: ["task-1"])
      expect(result.outputs.map(&:id)).not_to include("t1")
      expect(result.protected[:running_task]).to eq(1)
    end

    it "cuts outputs only and leaves the input conversation untouched" do
      entries = conversation
      before = Marshal.dump(entries)
      result = plan(entries)
      expect(result.outputs).not_to be_empty
      expect(result.outputs.map(&:id)).to all(satisfy { |id| id.start_with?("t") })
      expect(Marshal.dump(entries)).to eq(before)
    end
  end

  describe "the recent part and levels" do
    it "keeps at least five steps and does not cut a giant last step" do
      entries = conversation
      entries[-2] = step(8, output: "#{"z" * 100_000}\nexit: 0")[1]
      result = plan(entries)
      expect(result.kept_steps).to eq(5)
      expect(result.outputs.map(&:id)).not_to include("t8")
    end

    it "keeps the whole conversation when there are fewer than five steps" do
      result = plan(conversation(steps: 3))
      expect(result.kept_steps).to eq(3)
      expect(result.outputs).to be_empty
    end

    it "cuts each older parallel output by its own merit" do
      entries = [{ role: "system", content: "system" }, { role: "user", content: "go" },
                 { role: "model", content: "", tool_calls: [call("c1a", "execute", { "command" => "a" }),
                                                            call("c1b", "execute", { "command" => "b" }),
                                                            call("c1c", "execute", { "command" => "c" })] },
                 { role: "tool_response", content: "[execute]\n#{"x" * 9900}", tool_call_id: "c1a", tool_ids: ["t1"] },
                 { role: "tool_response", content: "[execute]\nsmall", tool_call_id: "c1b", tool_ids: ["t2"] },
                 { role: "tool_response", content: "[execute]\n#{"x" * 4000}", tool_call_id: "c1c", tool_ids: ["t3"] },
                 *(2..6).flat_map { |n| step(n + 1) },
                 { role: "model", content: "done" }]
      result = plan(entries, pinned: Set["t3"])
      expect(result.outputs.map(&:id)).to eq(["t1"])
      expect(result.protected).to include(small: 1, pinned: 1)
    end

    it "holds a plan that frees less than 20% of the limit, and cuts at 20%" do
      entries = conversation
      at = plan(entries).freed_tokens * 5
      expect(plan(entries, limit: at)).to be_made
      held = plan(entries, limit: at + 1)
      expect(held).to have_attributes(held?: true, made?: false, outputs: [], freed_tokens: 0)
    end

    it "measures against the request's size when that is smaller, or when no limit is known" do
      entries = conversation
      expect(plan(entries, limit: 1_000_000)).to be_held
      expect(plan(entries, limit: 1_000_000, size: 8_000)).to be_made
      expect(plan(entries, limit: nil, size: 8_000)).to be_made
      expect(plan(entries, limit: nil, size: 1_000_000)).to be_held
    end

    it "keeps just the last step after a refusal, without a minimum, when the usual plan would hold" do
      entries = conversation(steps: 2, size: 1000)
      expect(plan(entries, limit: 10_000)).to be_held
      last = plan(entries, limit: 10_000, refused: true)
      expect(last).to be_made
      expect(last.kept_steps).to eq(1)
      expect(last.outputs.map(&:id)).to eq(["t1"])
    end

    it "keeps to the usual plan after a refusal when that one cuts" do
      expect(plan(conversation, refused: true)).to eq(plan(conversation))
    end

    it "holds after a refusal when nothing old can go" do
      expect(plan(conversation(steps: 1), refused: true)).to be_held
      expect(plan([{ role: "user", content: "go" }], refused: true)).to be_held
    end
  end

  describe "the pointer and determinism" do
    def pointer(name, output, args: {}, path: "/s/cut/1.txt")
      entries = replace_step(conversation(steps: 2), 1, name, args, output)
      described_class.pointer(Samagotchi::LLMContextStale.paired_runs(entries).first, path: path)
    end

    it "says a file's text was removed, can't be seen, and must be read again before it is used" do
      text = pointer("read", "a" * 4000, args: { "path" => "a.rb" }, path: nil)
      expect(text).to eq("(removed by chi to save space: 4007 characters. You can't see this text any more, and what " \
                         "you remember of it may be wrong. Read the file again before you state or use any detail of it.)")
    end

    it "names the saved whole text" do
      expect(pointer("web_fetch", "a" * 4000))
        .to eq("(removed by chi to save space: 4012 characters. You can't see this text any more, and what " \
               "you remember of it may be wrong. Read /s/cut/1.txt before you state or use any detail of it.)")
    end

    it "says only the end is shown where execute's last 200 characters stay" do
      output = "#{"x" * 4000}\nexit: 0"
      text = pointer("execute", output)
      expect(text).to eq("(shortened by chi to save space: 4018 characters, and only the end is shown below. You can't " \
                         "see the rest any more, and what you remember of it may be wrong. Read /s/cut/1.txt before you state " \
                         "or use any detail of it.)\n…its end:\n#{output[-200..]}")
      expect(pointer("execute", output)).to eq(text)
    end

    it "stays short besides the path and the tail" do
      texts = [pointer("read", "a" * 400_000), pointer("web_fetch", "a" * 400_000, path: ""),
               pointer("execute", "a" * 400_000, path: "")]
      expect(texts.map { |text| text.split("\n…its end:\n").first.length }).to all(be <= 300)
    end

    it "returns the same frozen plan and bytes for the same conversation" do
      entries = conversation
      first = plan(entries)
      second = plan(entries)
      expect(first).to eq(second)
      expect(first).to be_frozen
      expect(first.outputs).to be_frozen
      expect(first.protected).to be_frozen
    end
  end

  describe ".make!" do
    around { |example| Dir.mktmpdir("chi-cut") { |dir| (@dir = dir) && example.run } }

    let(:events) { [] }
    let(:logged) { [] }

    before do
      allow(Samagotchi::Log).to receive(:info) { |_tag, event, **fields| logged << [event, fields] }
      allow(Samagotchi::Log).to receive(:warn) { |_tag, event, **fields| logged << [event, fields] }
    end

    def place(**fields)
      described_class::Place.new(session_dir: @dir, cwd: "/work/shop", pinned: Set.new, protect_steps: 0, running_tasks: [], layers: [],
                                 model: "m", **fields)
    end

    def make!(entries, place: self.place, **fields)
      limit = Samagotchi::LLMContextCut::Limit.new(tokens: 1000, why: :window)
      described_class.make!(entries, place, limit: limit, size: 9000, window: 1250, iteration: 3, emit: ->(event) { events << event }, **fields)
    end

    def sent(entries) = Samagotchi::LLMContextView.new.messages(entries)

    it "sends old outputs as pointers to files that hold their text, and tells the model on the tail" do
      entries = conversation
      replace_step(entries, 1, "read", { "path" => "lib/cart.rb" }, "a" * 4000)
      expect(make!(entries)).to be(true)

      texts = sent(entries)
      expect(texts[3][:content]).to start_with("[read] (removed by chi to save space: 4007 characters.").and include("Read the file again")
      path = texts[5][:content][%r{Read (/\S+\.txt) before}, 1]
      expect(path).to start_with(File.join(@dir, "tool_output", "cut", "execute-"))
      expect("[execute]\n#{File.read(path)}").to eq(entries[5][:content])
      expect(Dir.glob(File.join(@dir, "tool_output", "cut", "*")).size).to eq(1) # t2 and t3 hold the same text; a read needs none
      expect(entries.last).to eq(
        role: "system", kind: "context",
        content: "[CONTEXT: chi removed the text of 3 old tool outputs to save space; you can't see it any more. Before you state or use " \
                 "a detail of one, read it again: each one says where. The user's messages, your answers and your last 5 steps are whole.]"
      )
    end

    it "shows one row and logs one record" do
      entries = conversation
      make!(entries)

      expect(events.map { |event| event.values_at(:type, :why) }).to eq([[:llm_context_edited, "window"]])
      expect(events.first[:text]).to match(/\A✂ chi shortened 3 old outputs · frees ~2\.\dk tokens \(the context window was full\)\z/)
      expect(logged.map(&:first)).to eq(["llm_context_cut"])
      fields = logged.first.last
      batch = Samagotchi::LLMContextEdit.batches(entries).first
      expect(fields).to include(why: :window, limit: 1000, before: 9000, window: 1250, outputs: 3, kept_steps: 5, batch: batch, entry: 3,
                                iteration: 3, model: "m")
      expect(fields[:freed]).to be_between(2400, 3000)
      expect(fields[:after]).to eq(9000 - fields[:freed])
      expect(fields[:tail]).to be_positive
      expect(fields).to have_key(:seconds)
    end

    it "names the budget that was reached, and an overflow" do
      limit = Samagotchi::LLMContextCut::Limit.new(tokens: 4000, why: :budget)
      described_class.make!(conversation, place, limit: limit, size: 4000, emit: ->(event) { events << event })
      make!(conversation, refused: true)

      expect(events.map { |event| event[:text][/\(.*\)/] }).to eq(["(the budget of 4k was reached)", "(after a context overflow)"])
      expect(logged.map { |_, fields| fields[:why] }).to eq(%i[budget overflow])
    end

    it "gives the same bytes when it is made again, and after a restore" do
      first = conversation
      second = conversation
      [first, second].each { |entries| make!(entries) }
      expect(sent(first).map { |entry| entry[:content] }).to eq(sent(second).map { |entry| entry[:content] })

      first.each { |entry| entry.delete(:edits) }
      first.pop
      make!(first)
      expect(sent(first).map { |entry| entry[:content] }).to eq(sent(second).map { |entry| entry[:content] })
    end

    it "leaves the caller's messages as they were (a checkpoint's shallow copies)" do
      entries = conversation
      before = Marshal.dump(entries)
      make!(entries.map(&:dup))
      expect(Marshal.dump(entries)).to eq(before)
    end

    it "holds without a change, and logs the hold once when asked to" do
      entries = conversation(steps: 3)
      before = Marshal.dump(entries)
      expect([make!(entries), make!(entries, log_hold: false)]).to eq([false, false])

      expect(Marshal.dump(entries)).to eq(before)
      expect(events).to be_empty
      expect(logged.map { |event, fields| [event, fields[:outputs], fields[:held]] }).to eq([["llm_context_cut", 0, true]])
    end

    it "leaves an output whole when its file can't be written" do
      entries = conversation
      replace_step(entries, 1, "read", { "path" => "lib/cart.rb" }, "a" * 4000)
      allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::ENOSPC)

      expect(make!(entries)).to be(true)
      expect(Samagotchi::LLMContextEdit.on(entries[3]).keys).to eq(["t1"])
      expect(entries[5]).not_to have_key(:edits)
      expect(logged.map(&:first)).to eq(%w[llm_context_cut_unsaved llm_context_cut])

      entries = conversation
      expect(make!(entries)).to be(false)
      expect(entries.none? { |entry| entry.key?(:edits) || entry[:kind] }).to be(true)
    end

    it "cuts only reads in a session with no folder" do
      entries = conversation
      replace_step(entries, 1, "read", { "path" => "lib/cart.rb" }, "a" * 4000)
      make!(entries, place: place(session_dir: nil))

      expect(entries.flat_map { |entry| Samagotchi::LLMContextEdit.on(entry).keys }).to eq(["t1"])
    end
  end
end
