# frozen_string_literal: true

require "samagotchi/terminal_ui"

RSpec.describe Samagotchi::TerminalUI::EventRenderer do
  # Records the drawing calls; lines carry the duration for easy assertions.
  let(:view) do
    Class.new do
      attr_reader :calls, :lines

      def initialize
        @calls = []
        @lines = []
      end

      def format_tool_activity_line(activity, duration_ms: nil)
        [activity[:tool], duration_ms].compact.join(" ")
      end

      def print_line(text) = @lines << text

      def method_missing(name, *_args)
        @calls << name
      end

      def respond_to_missing?(*) = true
    end.new
  end
  let(:now) { [10.0] }
  let(:renderer) { described_class.new(view, clock: -> { now.first }) }
  let(:activity) { { action: "reading file", tool: "read", params: "path=a", status: "ok" } }

  def tool_events(activity, iteration: 1, call_index: 1)
    base = { iteration: iteration, call_index: call_index, tool: activity[:tool] }
    [base.merge(type: :tool_call_started, call: { name: activity[:tool] }), base.merge(type: :tool_call_completed, activity: activity)]
  end

  it "times a joined running call's row from its start (the replayed started event's elapsed_ms), not from the join" do
    renderer.call({ type: :tool_call_started, iteration: 1, call_index: 1, tool: "read", elapsed_ms: 60_000 })
    now[0] += 2.0
    renderer.call({ type: :tool_call_completed, iteration: 1, call_index: 1, tool: "read", activity: activity })

    expect(view.lines).to eq(["read 62000.0"])
  end

  it "prints a line per plugin steer after the merge note, and no note for a steer-only merge" do
    view.define_singleton_method(:format_steer_line) { |source:, text:| "#{source}> nudged: #{text}" }
    renderer.call({ type: :pending_input_merged, count: 1, content: "also", steers: [{ source: "check-in", text: "status?" }] })
    renderer.call({ type: :pending_input_merged, count: 0, content: nil, answer: nil, steers: [{ source: "check-in", text: "again" }] })

    expect(view.lines).to eq(["(1 message merged into the running turn)", "check-in> nudged: status?", "check-in> nudged: again"])
  end

  it "prints a delegate report as the child's line, and counts only the other merged messages" do
    view.define_singleton_method(:report_line) { |report| "report> #{report.lines.first.strip}" }
    renderer.call({ type: :pending_input_merged, count: 3, content: "x", reports: ["session: c1\nstatus: answered", "session: c2\nstatus: failed"] })

    expect(view.lines).to eq(["report> session: c1", "report> session: c2", "(1 message merged into the running turn)"])
  end

  it "prints a line when the loop asks again after an empty answer, ending the spinner first" do
    view.define_singleton_method(:format_empty_retry_line) { |event| "retry #{event[:attempt]}/#{event[:of]}" }
    renderer.call({ type: :empty_answer_retry, iteration: 1, attempt: 1, of: 1 })

    expect(view.calls).to include(:finish_thinking_spinner)
    expect(view.lines).to eq(["retry 1/1"])
  end

  it "prints a batch of LLM context edits as its ✂ line, ending the spinner first" do
    view.define_singleton_method(:format_llm_context_line) { |event| event[:text] }
    renderer.call({ type: :llm_context_edited, moment: "request", text: "✂ forgot 1 output · frees ~200 tokens" })

    expect(view.calls).to include(:finish_thinking_spinner)
    expect(view.lines).to eq(["✂ forgot 1 output · frees ~200 tokens"])
  end

  it "prints the answer a merge follows, then the merge note" do
    renderer.call({ type: :pending_input_merged, count: 1, content: "also", answer: "the essay" })
    renderer.call({ type: :pending_input_merged, count: 2, content: "a\n\nb" })

    expect(view.lines).to eq(["the essay", "(1 message merged into the running turn)",
                              "(2 messages merged into the running turn)"])
    expect(view.calls).to include(:finish_thinking_spinner)
  end

  it "prints a hook's notice under the bundle's name, or as hook" do
    renderer.call({ type: :hook_notice, hook: "known_names.rb (bundle known-names)", text: 'rejected execute: "x" looks like "y"', level: :info })
    renderer.call({ type: :hook_notice, hook: "audit.rb (config)", text: "stopped the turn: enough", level: :warn })
    expect(view.lines).to eq(['known-names> rejected execute: "x" looks like "y"', "hook> warning: stopped the turn: enough"])
  end

  it "prints chi's own notice (a bare-word hook, e.g. thinking) under that word" do
    renderer.call({ type: :hook_notice, hook: "thinking", text: "off wasn't honoured", level: :warn })
    expect(view.lines).to eq(["thinking> warning: off wasn't honoured"])
  end

  it "prints a notice marked fallback_for: display (the terminal doesn't render the display's links)" do
    renderer.call({ type: :hook_notice, hook: "source_links.rb (bundle source-links)", text: "sources: JIRA-1", level: :info,
                    fallback_for: :display })
    expect(view.lines).to eq(["source-links> sources: JIRA-1"])
  end

  describe "cards" do
    let(:view) do
      Class.new do
        include Samagotchi::TerminalUI::Formatting

        attr_reader :lines

        def initialize = @lines = []
        def print_line(text) = @lines << text
        def color_output? = false
        def card_width = 40
      end.new
    end
    let(:card) do
      { type: :card, id: "c1", source: "sample-plugin", title: "Hello", level: :info,
        body: "hello, Jordan (session 3f2a, 2 messages). A longer line that wraps at the frame's width.\n\n  - kept indent",
        actions: [{ label: "Again", command: "/hello again" }, { label: "/x", command: "/x" }] }
    end

    it "prints a framed block: the title and source, the wrapped body, the actions" do
      renderer.call(card)
      expect(view.lines.last.split("\n")).to eq([
        "┌ Hello · sample-plugin",
        "│ hello, Jordan (session 3f2a, 2",
        "│ messages). A longer line that wraps at",
        "│ the frame's width.",
        "│",
        "│   - kept indent",
        "│ → /hello again  Again",
        "│ → /x",
        "└"
      ])
    end

    it "prints a url action as its label, then the whole address on its own line (no rail, not wrapped)" do
      url = "https://linear.app/oauth/authorize?client_id=#{"c" * 60}&state=abc"
      renderer.call(card.merge(body: "", actions: [{ label: "Open sign-in page", url: url },
                                                   { label: "Bad", url: "javascript:alert(1)" }]))
      expect(view.lines.last.split("\n")).to eq(["┌ Hello · sample-plugin", "│ → Open sign-in page", url, "└"])
    end

    it "prints a card's rows, each with its actions under it, then the card's own" do
      renderer.call(card.merge(body: "", rows: [{ title: "coordinator", sub: "~/p/s · 3 h ago" }, { title: "plan", sub: "" }],
                               actions: [{ label: "Show", command: "/claude show 1a2b", row: 0 },
                                         { label: "Pair", command: "/claude pair 1a2b", row: 0 },
                                         { label: "Pair", command: "/claude pair 5e6f", row: 1 },
                                         { label: "Cancel", command: "/claude unpair" }]))
      expect(view.lines.last.split("\n")).to eq([
        "┌ Hello · sample-plugin",
        "│ coordinator · ~/p/s · 3 h ago",
        "│   → /claude show 1a2b  Show",
        "│   → /claude pair 1a2b  Pair",
        "│ plan",
        "│   → /claude pair 5e6f  Pair",
        "│ → /claude unpair  Cancel",
        "└"
      ])
    end

    it "prints a card shown again under its id, marked (updated)" do
      renderer.call(card)
      renderer.call(card.merge(title: "Hello 2", body: "", actions: []))
      expect(view.lines.last.split("\n")).to eq(["┌ Hello 2 (updated) · sample-plugin", "└"])
      expect(renderer.card_shown?("c1")).to be true
      expect(renderer.card_shown?("c2")).to be false
    end

    it "shows the body's markdown plain: bold, code and headings' marks go, lists stay" do
      body = "## Counts\nThis session has **2** messages, __new__.\n\n- from the `sample-plugin` bundle\n```\nx = 1\n```"
      renderer.call(card.merge(body: body, actions: []))
      expect(view.lines.last.split("\n")).to eq([
        "┌ Hello · sample-plugin",
        "│ Counts",
        "│ This session has 2 messages, new.",
        "│",
        "│ - from the sample-plugin bundle",
        "│ x = 1",
        "└"
      ])
    end

    it "splits a word longer than a line" do
      expect(view.wrap_plain("#{"x" * 25} y", 10)).to eq(["xxxxxxxxxx", "xxxxxxxxxx", "xxxxx y"])
      expect(view.wrap_plain(" \n ", 10)).to eq([])
    end
  end

  it "prints a guardrail load warning" do
    renderer.call({ type: :guardrail_warning, message: "hook g.rb (config) failed to load (x)" })
    expect(view.lines).to eq(["guardrails> hook g.rb (config) failed to load (x)"])
    renderer.call({ type: :guardrail_warning, message: "plugin plugin.rb (bundle b) failed to load (x)", label: "plugins" })
    expect(view.lines.last).to eq("plugins> plugin plugin.rb (bundle b) failed to load (x)")
  end

  it "hands a completed tool call to the view (for its tally)" do
    renderer.call(tool_events(activity).last)
    expect(view.calls).to include(:tool_call_feedback_completed)
  end

  it "times each tool call from its own started/completed events" do
    started, completed = tool_events(activity)
    renderer.call(started)
    now[0] = 10.25
    renderer.call(completed)

    expect(view.lines).to eq(["read 250.0"])
  end

  it "leaves the approval wait out of a tool call's time (the row counts from the answer)" do
    started, completed = tool_events(activity)
    renderer.call(started)
    now[0] = 13.0
    renderer.call(completed.merge(waited_ms: 2750))

    expect(view.lines).to eq(["read 250.0"])
  end

  it "shows the event's duration when it carries one (the worker's, as the web and a reload show it)" do
    started, completed = tool_events(activity)
    renderer.call(started)
    now[0] = 13.0
    renderer.call(completed.merge(waited_ms: 2750, duration_ms: 248))

    expect(view.lines).to eq(["read 248"])
  end

  it "does not repeat streamed tool activity in the turn summary" do
    other = activity.merge(tool: "execute")
    tool_events(activity).each { |e| renderer.call(e) }

    renderer.call(type: :turn_completed, turn_summary: { tool_activity: [activity, other], output: "done", resumable: false })

    expect(view.lines).to eq(["read 0.0", "execute", "done"])
  end

  it "shows a turn with no answer as the muted notice, never as an (empty) answer" do
    view.define_singleton_method(:format_empty_answer_line) { |retries, refusal = nil| "no answer after #{retries}#{refusal}" }
    renderer.call(type: :turn_completed, turn_summary: { tool_activity: [], output: "", resumable: false,
                                                         empty_answer: { retries: 1 } })

    expect(view.lines).to eq(["no answer after 1"])
  end

  it "passes a refusal's category to the no-answer notice" do
    view.define_singleton_method(:format_empty_answer_line) { |retries, refusal = nil| "no answer #{retries} #{refusal[:category]}" }
    renderer.call(type: :turn_completed, turn_summary: { tool_activity: [], output: "", resumable: false,
                                                         empty_answer: { retries: 0, refusal: { category: "cyber" } } })

    expect(view.lines).to eq(["no answer 0 cyber"])
  end

  it "adds the iteration-limit notice to a resumable summary" do
    renderer.render_turn_summary(tool_activity: [], output: "", resumable: true)

    expect(view.lines).to eq(["", "iteration limit reached"])
  end

  it "resets its bookkeeping at :turn_started" do
    tool_events(activity).each { |e| renderer.call(e) }
    renderer.call(type: :turn_started)

    renderer.render_turn_summary(tool_activity: [activity], output: "x", resumable: false)

    expect(view.lines.last(2)).to eq(%w[read x])
    expect(view.calls).to include(:reset_turn_feedback)
  end

  describe "events that arrived over the Bridge (JSON, string keys)" do
    def wire(event) = JSON.parse(JSON.generate(event))

    it "renders them exactly as the local symbol-keyed events" do
      events = [
        { type: :turn_started, origin: { client_id: "web:1" } },
        { type: :generation_started, iteration: 1 },
        { type: :generation_chunk, iteration: 1, content: "hi", payload: { "usage" => nil } },
        { type: :generation_retrying, attempt: 2 },
        { type: :generation_completed, iteration: 1 },
        *tool_events(activity),
        { type: :turn_completed, turn_summary: { tool_activity: [activity], output: "done", resumable: true,
                                                 context_status: { est_pct: 12, bucket: :low } } }
      ]
      local = view.class.new
      wired = view.class.new
      local_renderer = described_class.new(local, clock: -> { 10.0 })
      wired_renderer = described_class.new(wired, clock: -> { 10.0 })

      events.each do |e|
        local_renderer.call(e)
        wired_renderer.call(wire(e))
      end

      expect(wired.calls).to eq(local.calls)
      expect(wired.lines).to eq(local.lines)
      expect(wired.lines).to eq(["read 0.0", "done", "iteration limit reached"])
    end

    it "tolerates a chunk or tool call without an iteration or params (the old chat backend)" do
      renderer.call(wire(type: :generation_chunk, content: "x"))
      renderer.call(wire(type: :tool_call_started, tool: "read", params: nil))
      renderer.call(wire(type: :tool_call_completed, tool: "read", activity: activity.merge(params: nil)))

      expect(view.lines).to eq(["read 0.0"])
    end
  end

  describe "turn ends (the words both TUIs share)" do
    let(:view) do
      Class.new do
        include Samagotchi::TerminalUI::Formatting

        attr_reader :lines

        def initialize = @lines = []
        def print_line(text) = @lines << text
        def finish_thinking_spinner; end
        def reset_turn_feedback; end
        def color_output? = false
      end.new
    end

    it "says a canceled prompt turn kept its partial progress; a canceled continue gets no hint" do
      renderer.call({ type: :turn_started, prompt: "go" })
      renderer.call({ type: :turn_canceled, cancellation_reason: :ctrl_c, duration_ms: 3100 })
      renderer.call({ type: :turn_started, prompt: nil, continue: true })
      renderer.call({ type: :turn_canceled, cancellation_reason: "user", duration_ms: 400 })

      expect(view.lines).to eq(["■ turn canceled (Ctrl-C) · 3.1s", "  partial progress kept; !rollback restores the pre-turn state",
                                "■ turn canceled (stopped) · 400ms"])
    end

    it "says which plugin stopped a turn" do
      renderer.call({ type: :turn_started, prompt: nil, continue: true })
      renderer.call({ type: :turn_canceled, cancellation_reason: :hook, cancelled_by: "loop-guard", duration_ms: 400 })

      expect(view.lines).to eq(["■ turn stopped by loop-guard · 400ms"])
    end

    it "shows a failed turn's summary, else its message (an image that couldn't be used)" do
      renderer.call({ type: :turn_failed, error_class: "Samagotchi::LLM::AuthError", message: "fw: set FW_KEY",
                      summary: "auth failed for host fw: set FW_KEY", duration_ms: 2000 })
      renderer.call({ type: :turn_failed, error_class: "Samagotchi::ImageStore::Error", message: "shot.png is too large" })

      expect(view.lines).to eq(["✕ turn failed: auth failed for host fw: set FW_KEY · 2.0s", "✕ turn failed: shot.png is too large"])
    end

    it "says a failed prompt turn kept its work (kept_steps); a failed continue gets no hint" do
      renderer.call({ type: :turn_started, prompt: "go" })
      renderer.call({ type: :turn_failed, message: "x", summary: "out of credits on host or", kept_steps: 3, duration_ms: 2000 })
      renderer.call({ type: :turn_started, prompt: nil, continue: true })
      renderer.call({ type: :turn_failed, message: "x", summary: "server error", kept_steps: 1, duration_ms: 400 })

      expect(view.lines).to eq(["✕ turn failed: out of credits on host or · 2.0s",
                                "  partial progress kept; !rollback restores the pre-turn state",
                                "✕ turn failed: server error · 400ms"])
    end
  end

  it "ignores events it does not render" do
    renderer.call(type: :reminder_injected, reminders: [])
    renderer.call(type: :turn_completed, result: "no summary")

    expect(view.lines).to be_empty
    expect(view.calls).to be_empty
  end

  describe ".init_line" do
    it "says a task started, and done with its summary; nothing for a failure (its card says it)" do
      started = { "type" => "plugin_init_started", "bundle" => "mcp", "id" => "mcp-1", "label" => "Starting x" }
      expect(described_class.init_line(described_class.symbolize(started))).to eq("mcp> Starting x…")
      expect(described_class.init_line({ type: :plugin_init_finished, bundle: "mcp", label: "Starting x", ok: true,
                                         summary: "x ready, 2 tools" })).to eq("mcp> ✓ x ready, 2 tools")
      expect(described_class.init_line({ type: :plugin_init_finished, bundle: "b", label: "Indexing", ok: true }))
        .to eq("b> ✓ Indexing: done")
      expect(described_class.init_line({ type: :plugin_init_finished, bundle: "b", label: "x", ok: false, error: "e" })).to be_nil
    end
  end
end

RSpec.describe Samagotchi::TerminalUI::Formatting, "#format_steer_line" do
  let(:view) do
    Class.new do
      include Samagotchi::TerminalUI::Formatting

      def color_output? = false
    end.new
  end

  it "is one line: the source, nudged:, the text's first line cut" do
    expect(view.format_steer_line(source: "check-in", text: "status?")).to eq("check-in> nudged: status?")
    expect(view.format_steer_line(source: "check-in", text: "a" * 100)).to eq("check-in> nudged: #{"a" * 79}…")
    expect(view.format_steer_line(source: "", text: "one\ntwo")).to eq("plugin> nudged: one…")
  end
end

RSpec.describe Samagotchi::TerminalUI::Formatting, "#format_empty_retry_line" do
  it "says the loop asks again, with the attempt" do
    view = Class.new do
      include Samagotchi::TerminalUI::Formatting

      def color_output? = false
    end.new

    expect(view.format_empty_retry_line({ attempt: 1, of: 2 })).to eq("↻ empty answer, asking again (1/2)")
    expect(view.format_empty_retry_line({ attempt: 1, of: 1, stopped_by: "loop-guard" }))
      .to eq("↻ cut by loop-guard, asking again (1/1)")
  end
end

RSpec.describe Samagotchi::TerminalUI::Formatting, "#report_line" do
  let(:view) do
    Class.new do
      include Samagotchi::TerminalUI::Formatting

      def color_output? = false
    end.new
  end

  it "names the child and its status, then the reply's first line, cut" do
    expect(view.report_line("session: 3f2a1c9e-aaaa\nstatus: answered\n---\n3 lines\nmore")).to eq("delegate report> 3f2a1c9e answered: 3 lines")
    expect(view.report_line("session: 3f2a1c9e-aaaa\nstatus: failed\nthe child's turn failed; its session shows what happened"))
      .to eq("delegate report> 3f2a1c9e failed: the child's turn failed; its session shows what happened")
    expect(view.report_line("session: 3f2a1c9e\nstatus: answered\n---\n#{"a" * 100}")).to eq("delegate report> 3f2a1c9e answered: #{"a" * 79}…")
  end
end

RSpec.describe Samagotchi::TerminalUI::Formatting, "#join_prompt_line" do
  let(:view) do
    Class.new do
      include Samagotchi::TerminalUI::Formatting

      def color_output? = false
    end.new
  end

  it "shows a wake turn's reports as the child's lines, a prompt as the user's" do
    reports = { role: "user", kind: "input", source: "delegate_report",
                content: "session: aaaaaaaa-1\nstatus: answered\n---\n3\n\nsession: bbbbbbbb-2\nstatus: answered\n---\n2" }
    expect(view.join_prompt_line(reports)).to eq("delegate report> aaaaaaaa answered: 3\ndelegate report> bbbbbbbb answered: 2")
    expect(view.join_prompt_line({ role: "user", content: "hi" })).to eq("user> hi")
  end

  it "shows a visitor's opener (saved with its sender) by that sender" do
    expect(view.join_prompt_line({ role: "user", content: "hi", turn_id: "t", source: "agent:codex" })).to eq("agent codex> hi")
  end
end
