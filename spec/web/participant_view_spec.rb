# frozen_string_literal: true

require "json"
require "samagotchi/context_note"
require "samagotchi/participant_turns"
require "samagotchi/web/participant_view"
require "samagotchi/bridge/audience_text_guard"

RSpec.describe Samagotchi::Web::ParticipantView do
  let(:viewer) { Samagotchi::Redact::Viewer.new(author: "p:p_1", cwd: "/home/o/proj", home: "/home/o", secrets: ["OWNERTOKEN123"]) }

  def shown(event) = described_class.event(JSON.parse(JSON.generate(event)), viewer)

  # Every event type chi emits (`type: :name` in lib) and every type the
  # web's stream handlers take is decided: a participant gets it
  # (EVENTS) or never does (DROPPED). A new type fails here until it is
  # named; unnamed, the filter drops it.
  describe "the event types" do
    # Not the owner's events: setting kinds, and turn_settled (the participant
    # audience's own, written after its gate; the page re-reads at it).
    NOT_EVENTS = %w[bool choice enum float integer string turn_settled].freeze

    def emitted
      found = Set.new
      Dir[File.expand_path("../../lib/**/*.rb", __dir__)].each do |file|
        File.read(file).scan(/\btype: :([a-z_]+)/) { found << Regexp.last_match(1) }
      end
      handlers = File.read(File.expand_path("../../lib/samagotchi/web/public/stream_handlers.js", __dir__))
      handlers.scan(/^ {4}([a-z_]+): (?:async )?\(/) { found << Regexp.last_match(1) }
      found - NOT_EVENTS
    end

    it "names every emitted type as shown or dropped, never both" do
      known = described_class::EVENTS.keys + described_class::DROPPED
      expect(emitted.to_a.sort - known).to eq([])
      expect(described_class::EVENTS.keys & described_class::DROPPED).to eq([])
    end

    it "is what the main page's stream handlers draw (stream_handlers.js, participant_main.js's own), no more" do
      public_dir = File.expand_path("../../lib/samagotchi/web/public", __dir__)
      handlers = File.read(File.join(public_dir, "stream_handlers.js")).scan(/^ {4}([a-z_]+):/).flatten
      wrapped = File.read(File.join(public_dir, "participant_main.js")).scan(/"([a-z_]+)"/).flatten
      # snapshot: a no-cursor join's frame (the participant audience's stream), which re-reads.
      expect(described_class::EVENTS.keys - handlers - wrapped).to eq([])
    end

    it "drops every DROPPED type and an unknown one, whatever they carry" do
      (described_class::DROPPED + ["brand_new_event"]).each do |type|
        expect(shown({ type: type, event_seq: 3, output: "secret", text: "x" })).to be_nil, type
      end
      expect(shown({ output: "no type" })).to be_nil
    end

    it "drops a model switch's mark (ModelSwitchMark): a participant never sees the owner's model" do
      expect(shown({ type: :hook_notice, hook: "model", text: "gemma-4 → qwen-3.5 · Dec 3, 09:31", level: :info,
                     between_turns: true, event_seq: 4 })).to be_nil
      expect(shown({ type: :hook_notice, hook: "model", text: "still gemma-4; qwen: unknown host", level: :warn,
                     between_turns: true, event_seq: 5 })).to be_nil
    end

    it "keeps only named fields of every shown type, whatever an event carries" do
      noisy = { event_seq: 7, turn_id: "t", iteration: 1, call_index: 0, text: "hi", tool: "read", output: "SECRET OUTPUT",
                params: "cat ~/.ssh/id_rsa", call: { name: "execute" }, thinking: "plan", pending_question: { q: 1 },
                session_id: "s", cost: 1.5, file: "/home/o/x", counts: { total_tokens: 1 }, origin: { client_id: "web:1" } }
      allowed = %w[type event_seq turn_id iteration call_index text tool status prompt author author_name mine
                   participant_mode automatic continue restarted verdict items kind]
      described_class::EVENTS.each_key do |type|
        out = shown(noisy.merge(type: type))
        next if out.nil?

        expect(out.keys - allowed).to eq([]), type
        expect(JSON.generate(out)).not_to include("SECRET", "ssh", "execute", "plan", "/home/o"), type
      end
    end
  end

  describe "a generation asked again" do
    it "passes the reason only when it is the overflow's, and never the host's words" do
      event = { type: :generation_retrying, iteration: 2, restarted: true, status: 400, error_message: "host SECRET: too long" }

      expect(shown(event.merge(reason: "context_overflow")))
        .to eq("type" => "generation_retrying", "iteration" => 2, "restarted" => true, "reason" => "context_overflow")
      expect(shown(event.merge(reason: "host SECRET"))).to eq("type" => "generation_retrying", "iteration" => 2, "restarted" => true)
    end
  end

  # A stored image ref as the worker has it, and what the viewer's own gets of it.
  STORED = { file: "images/0123456789abcdef.png", name: "shot.png", width: 3, height: 2, mime: "image/png", bytes: 99,
             source: "user" }.freeze
  STORED_SHOWN = { "file" => "images/0123456789abcdef.png", "name" => "shot.png", "width" => 3, "height" => 2 }.freeze

  describe ".image_refs (a message's, a turn's, a queued entry's images)" do
    def refs(images, author) = described_class.send(:image_refs, JSON.parse(JSON.generate(images)), author, viewer)

    it "gives the viewer's own stored refs without source, bytes or mime; drops any other file; another's as a count" do
      expect(refs([STORED], "p:p_1")).to eq([STORED_SHOWN])
      expect(refs([STORED, { file: "/home/o/proj/shot.png", name: "x" }, { file: "images/../x.png" }, "x"], "p:p_1"))
        .to eq([STORED_SHOWN])
      expect(refs([{ file: "/home/o/proj/shot.png" }], "p:p_1")).to be_nil
      expect(refs([STORED, STORED], "p:p_2")).to eq(2)
      expect(refs([STORED], nil)).to eq(1)
      expect(refs([], "p:p_1")).to be_nil
      expect(refs(nil, "p:p_1")).to be_nil
    end

    it "shows the viewer's own turn_started with its refs, another's with a count" do
      own = { type: :turn_started, prompt: "look", turn_id: "t1", author: "p:p_1", origin: { client_id: "participant:p_1" }, images: [STORED] }
      expect(shown(own)["images"]).to eq([STORED_SHOWN])
      expect(shown(own.merge(author: "p:p_2", origin: { client_id: "participant:p_2" }))["images"]).to eq(1)
      expect(shown(own.except(:author).merge(origin: { client_id: "web:tab" }))["images"]).to eq(1)
    end

    it "gives the running turn (current_turn) the viewer's own refs, another's a count" do
      own = { "prompt" => "look", "turn_id" => "t1", "author" => "p:p_1", "origin" => { "client_id" => "participant:p_1" },
              "images" => [STORED.transform_keys(&:to_s)] }
      expect(described_class.current_turn(own, viewer)["images"]).to eq([STORED_SHOWN])
      other = own.merge("author" => "p:p_2", "origin" => { "client_id" => "participant:p_2" })
      expect(described_class.current_turn(other, viewer)["images"]).to eq(1)
    end

    it "shows the viewer's own message with its refs, another's with a count" do
      list = [{ role: "user", content: "mine", turn_id: "t1", author: "p:p_1", images: [STORED] },
              { role: "user", content: "theirs", turn_id: "t2", author: "p:p_2", images: [STORED] }]
      expect(described_class.messages(list, viewer).map { |m| m["images"] }).to eq([[STORED_SHOWN], 1])
    end
  end

  describe ".event" do
    it "shows a person's turn with its prompt and author, an automatic one without its text" do
      expect(shown({ type: :turn_started, prompt: "is step 3 safe?", turn_id: "t1", author: "p:p_1", author_name: "Alex",
                     origin: { client_id: "participant:p_1", enqueued_id: "e1", author: "p:p_1" }, images: [{ file: "/x.png" }],
                     cut_after: 3, session_id: "s" }))
        .to eq("type" => "turn_started", "turn_id" => "t1", "prompt" => "is step 3 safe?", "author" => "p:p_1",
               "author_name" => "Alex", "mine" => true)
      expect(shown({ type: :turn_started, prompt: "fix it", turn_id: "t2", author: "p:p_1", participant_mode: "pair",
                     origin: { client_id: "participant:p_1", author: "p:p_1" } }))
        .to include("author" => "p:p_1", "participant_mode" => "pair")
      expect(shown({ type: :turn_started, prompt: "x", author: "p:p_1", participant_mode: "<b>", origin: { client_id: "participant:p_1" } }))
        .not_to have_key("participant_mode")
      expect(shown({ type: :turn_started, prompt: "owner's", origin: { client_id: "web:tab" } }))
        .to eq("type" => "turn_started", "prompt" => "owner's")
      expect(shown({ type: :turn_started, prompt: "check the deploy", origin: { client_id: "system:reminder" } }))
        .to eq("type" => "turn_started", "automatic" => true)
      expect(shown({ type: :turn_started, prompt: nil, continue: true, origin: { client_id: "web:t" } }))
        .to eq("type" => "turn_started", "continue" => true)
    end

    describe "a failed turn's prompt handed back (prompt_restored)" do
      let(:restored) do
        { type: :prompt_restored, event_seq: 9, prompt: "look at this", images: [STORED], model: "secret-model",
          output: "SECRET OUTPUT", error: "/home/o/x boom", source: "user",
          verify: { turn_id: "3f2b8a52-6c1d-4e4a-9b1e-0a1b2c3d4e5f", quote: "THEIR QUOTE" },
          revises: { turn_id: "3f2b8a52-6c1d-4e4a-9b1e-0a1b2c3d4e5f" },
          origin: { client_id: "participant:p_1", enqueued_id: "e1", author: "p:p_1", source: "participant" } }
      end

      it "gives the viewer their own text and their own image refs, in the shape the page reads" do
        expect(shown(restored)).to eq(
          "type" => "prompt_restored", "event_seq" => 9, "prompt" => "look at this", "images" => [STORED_SHOWN],
          "verify" => { "turn_id" => "3f2b8a52-6c1d-4e4a-9b1e-0a1b2c3d4e5f", "quote" => "THEIR QUOTE" },
          "revises" => { "turn_id" => "3f2b8a52-6c1d-4e4a-9b1e-0a1b2c3d4e5f" },
          "origin" => { "client_id" => "participant:p_1", "enqueued_id" => "e1", "author" => "p:p_1" }
        )
      end

      it "does not restore a malformed, boolean or missing Verify claim" do
        [restored.merge(verify: { turn_id: "" }), restored.merge(verify: true), restored.except(:verify)].each do |event|
          expect(shown(event)).not_to have_key("verify")
        end
      end

      it "gives nothing for another person's or the owner's turn" do
        expect(shown(restored.merge(origin: restored[:origin].merge(author: "p:p_2", client_id: "participant:p_2")))).to be_nil
        expect(shown(restored.merge(origin: { client_id: "web:tab", enqueued_id: "e1" }))).to be_nil
        expect(shown(restored.merge(origin: nil))).to be_nil
        expect(shown(restored.except(:origin))).to be_nil
      end
    end

    it "marks no turn as the owner's own when the owner looks through the participant view" do
      owner = Samagotchi::Redact::Viewer.new(cwd: "/p")
      out = described_class.event({ "type" => "turn_started", "author" => "p:p_1", "origin" => { "client_id" => "participant:p_1" } }, owner)
      expect(out).not_to have_key("mine")
    end

    it "keeps a chunk's visible text only, and drops a thinking-only chunk" do
      expect(shown({ type: :generation_chunk, text: "Yes", thinking: "hmm", tool_call: "x", counts: { total_tokens: 9 }, iteration: 2 }))
        .to eq("type" => "generation_chunk", "text" => "Yes", "iteration" => 2)
      expect(shown({ type: :generation_chunk, text: "", thinking: "hmm" })).to be_nil
    end

    it "shows a tool row as its name and a project path only" do
      expect(shown({ type: :tool_call_started, tool: "read", ref: { kind: "file", path: "/home/o/proj/docs/plan.md" },
                     title: "docs/plan.md", params: "docs/plan.md", view: { command: "x" }, iteration: 1, call_index: 0 }))
        .to eq("type" => "tool_call_started", "tool" => "read",
               "ref" => { "kind" => "file", "path" => "docs/plan.md" }, "iteration" => 1, "call_index" => 0)
      expect(shown({ type: :tool_call_started, tool: "read", ref: { kind: "file", path: "/home/o/proj/a.rb", line: 4, end_line: 9,
                                                                    id: "SECRET-ID" } }))
        .to include("ref" => { "kind" => "file", "path" => "a.rb", "line" => 4, "end_line" => 9 })
      home = Samagotchi::Redact::Viewer.new(cwd: "/home/o", home: "/home/o")
      expect(described_class.event({ "type" => "tool_call_started", "tool" => "read", "ref" => { "path" => "/home/o/.config/x.md" } }, home))
        .to eq("type" => "tool_call_started", "tool" => "read")
      expect(shown({ type: :tool_call_started, tool: "read", ref: { path: "/home/o/.ssh/id_rsa" } }))
        .to eq("type" => "tool_call_started", "tool" => "read")
      expect(shown({ type: :tool_call_started, tool: "execute", title: "curl -H 'Authorization: x'", params: "env" }))
        .to eq("type" => "tool_call_started", "tool" => "execute")
      expect(shown({ type: :tool_call_completed, output: "SECRET", activity: { status: "ok", action: "Read" }, iteration: 1,
                     call_index: 0, diff: {} }))
        .to eq("type" => "tool_call_completed", "status" => "ok", "activity" => { "status" => "ok" }, "iteration" => 1,
               "call_index" => 0)
    end

    it "shows a question, an approval or a Continue offer as its type and derived kind alone" do
      asked = ->(pending) { shown({ type: :question_requested, pending_question: pending, event_seq: 4 }) }
      expect(asked.call({ id: "q", question: "Allow execute: cat .env?", kind: "approval", approval: { command: "cat .env" } }))
        .to eq("type" => "question_requested", "event_seq" => 4, "kind" => "approval")
      expect(asked.call({ id: "q", question: "Child asks: rm -rf?", relay: { session: "CHILD-ID" } })["kind"]).to eq("approval")
      expect(asked.call({ id: "q", question: "Continue?", kind: "continue", limit: 40 })["kind"]).to eq("continue")
      expect(asked.call({ id: "q", question: "Which db?", options: %w[A B] })["kind"]).to eq("question")
      expect(asked.call({ id: "q", question: "Hook asks", kind: "hook", hook: "HOOK-NAME" })["kind"]).to eq("question")
      expect(asked.call(nil)["kind"]).to eq("question")
      expect(shown({ type: :continue_offered, context: "step limit" })).to eq("type" => "continue_offered", "kind" => "continue")
      expect(JSON.generate(asked.call({ id: "Q-ID", question: "Q-TEXT", kind: "approval", approval: { x: "Y" } })))
        .not_to include("Q-ID", "Q-TEXT", "approval\":{")
    end

    it "sends the viewer's own queued turn in the owner's shape, its stored image refs only; another's bare" do
      own = { type: :turn_enqueued, event_seq: 5, enqueued_id: "e1", client_id: "participant:p_1", prompt: "mine", author: "p:p_1",
              delivery: "queue", images: [{ file: "/home/o/proj/shot.png" }] }
      expect(shown(own)).to eq("type" => "turn_enqueued", "event_seq" => 5, "enqueued_id" => "e1", "client_id" => "participant:p_1",
                               "prompt" => "mine", "author" => "p:p_1", "delivery" => "queue")
      expect(shown(own.merge(images: [STORED, { file: "/home/o/proj/shot.png" }]))["images"]).to eq([STORED_SHOWN])
      expect(shown(own.merge(author: "p:p_2", prompt: "THEIRS"))).to eq("type" => "turn_enqueued", "event_seq" => 5)
      expect(shown(own.except(:author).merge(client_id: "web:o", prompt: "OWNERS"))).to eq("type" => "turn_enqueued", "event_seq" => 5)
    end

    it "names the viewer's own dequeued turn by its enqueued id, never the client that took it back; another's bare" do
      event = JSON.parse(JSON.generate({ type: :turn_dequeued, event_seq: 6, enqueued_id: "e1", client_id: "web:OWNER-TAB" }))
      expect(described_class.event(event, viewer, own_enqueued: ["e1"]))
        .to eq("type" => "turn_dequeued", "event_seq" => 6, "enqueued_id" => "e1")
      expect(described_class.event(event, viewer, own_enqueued: ["e2"])).to eq("type" => "turn_dequeued", "event_seq" => 6)
      expect(described_class.event(event, viewer)).to eq("type" => "turn_dequeued", "event_seq" => 6)
    end

    it "counts and names only the viewer's own merged lines: never a delegate's report or another person's line" do
      event = { type: :input_merged, event_seq: 7, count: 3,
                origins: [{ client_id: "participant:p_1", enqueued_id: "e1", author: "p:p_1" },
                          { client_id: "delegate:REPORT-ID", enqueued_id: "r1" },
                          { client_id: "participant:p_2", enqueued_id: "THEIR-ID", author: "p:p_2" }] }
      expect(shown(event)).to eq("type" => "input_merged", "event_seq" => 7, "count" => 1,
                                 "origins" => [{ "enqueued_id" => "e1", "client_id" => "participant:p_1", "author" => "p:p_1" }])
      expect(shown(event.merge(origins: event[:origins].drop(1)))).to eq("type" => "input_merged", "event_seq" => 7)
    end

    it "keeps a context_status's fill, token counts and bucket; never its model-facing line or the sources" do
      event = { type: :context_status, iteration: 2, status: "[CONTEXT: 41% used. GUIDANCE-LINE]", bucket: "40plus",
                source: "SERVER-SOURCE", context_window_source: "WINDOW-SOURCE", context_window_tokens: 10_000,
                usage: { estimated_pct: 41.5, estimated_used_tokens: 4150, estimated_remaining_tokens: 5850, window_tokens: 10_000,
                         window_source: "WINDOW-SOURCE", source: "SERVER-SOURCE", extra: "NEW-FIELD" } }
      expect(shown(event)).to eq("type" => "context_status", "iteration" => 2, "bucket" => "40plus", "context_window_tokens" => 10_000,
                                 "usage" => { "estimated_pct" => 41.5, "estimated_used_tokens" => 4150,
                                              "estimated_remaining_tokens" => 5850, "window_tokens" => 10_000 })
      # After a /model whose window didn't resolve: the fill is unknown.
      expect(shown({ type: :context_status, usage: nil, context_window_tokens: nil }))
        .to eq("type" => "context_status", "usage" => nil, "context_window_tokens" => nil)
      expect(JSON.generate(shown(event))).not_to include("GUIDANCE", '"status"', "SOURCE", "NEW-FIELD")
    end

    it "keeps a generation's decode speed only: never the session's tokens, cost or models" do
      event = { type: :generation_completed, iteration: 1, speed: { decode_tps: 42.5, source: "server" },
                tokens: { cost: 9.87, prompt_tokens: 100 }, model_segments: [{ model: "SEGMENT-MODEL" }],
                served_model: "SERVED-MODEL", served_expected_by: "HOST" }
      expect(shown(event)).to eq("type" => "generation_completed", "iteration" => 1,
                                 "speed" => { "decode_tps" => 42.5, "source" => "server" })
      expect(shown({ type: :generation_completed })).to eq("type" => "generation_completed")
    end

    it "keeps the working set's project files, relative, with state, tokens, ops, count and pinned; nothing else" do
      set = { type: :working_set_updated, at: 12,
              items: [{ kind: "file", key: "/home/o/proj/lib/a.rb", state: "live", tokens: 300, ops: %w[read edit], count: 2,
                        first_id: "FIRST-ID", pinned: true, has_drop: true },
                      { kind: "file", key: "/home/o/.ssh/id_rsa", state: "live", tokens: 1, ops: ["read"], count: 1 },
                      { kind: "memory", key: "MEMORY-NAME", state: "live", tokens: 5, ops: ["read"], count: 1 },
                      { kind: "url", key: "https://URL-ITEM.test", state: "live", tokens: 5, ops: ["read"], count: 1 }],
              adds: [{ kind: "file", key: "/home/o/proj/ADDED.md", label: "ADDED.md" }] }
      expect(shown(set)).to eq("type" => "working_set_updated", "at" => 12,
                               "items" => [{ "kind" => "file", "key" => "lib/a.rb", "state" => "live", "ops" => %w[read edit],
                                             "pinned" => true, "tokens" => 300, "count" => 2 }])
      %w[FIRST-ID has_drop id_rsa MEMORY-NAME URL-ITEM ADDED adds /home/o].each do |leak|
        expect(JSON.generate(shown(set))).not_to include(leak), leak
      end
    end

    it "turns a snapshot or reset frame into a bare marker: the page re-reads its review data" do
      frame = { type: "snapshot", snapshot: { messages: [{ role: "user", content: "secret" }], cards: [1] },
                session_state_snapshot: { participants: [{ id: "p_2" }], status: "idle" } }
      expect(shown(frame)).to eq("type" => "snapshot")
      expect(shown(frame.merge(type: "reset"))).to eq("type" => "reset")
    end

    # The last turn's drawing holds the owner's tool outputs and thinking.
    it "never carries a snapshot's last_turn_drawing" do
      drawing = { drawing: { prompt: "p", parts: [{ kind: "tool", tool: "read", output: "SECRET OUTPUT" }] }, end: { type: "turn_completed" } }
      frame = { type: "snapshot", snapshot: { messages: [], last_turn_drawing: drawing }, session_state_snapshot: { status: "idle" } }
      expect(shown(frame)).to eq("type" => "snapshot")
      expect(shown(frame.merge(type: "reset"))).to eq("type" => "reset")
    end

    it "allows only the verdict-card fields on a completed turn and redacts its reason" do
      event = shown({
        type: "turn_completed", result: { text: "private reply" }, output: "private output",
        verdict: {
          anchor: { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "claim" },
          verdict: "refuted", reason: "The owner token OWNERTOKEN123 is exposed.",
          by: "p:p_2", check_turn_id: "123e4567-e89b-12d3-a456-426614174001", at: "now",
          extra: "not allowed"
        }
      })

      expect(event).to eq(
        "type" => "turn_completed",
        "verdict" => {
          "anchor" => { "turn_id" => "123e4567-e89b-12d3-a456-426614174000", "quote" => "claim" },
          "verdict" => "refuted", "reason" => "The owner token [redacted] is exposed.",
          "by" => "p:p_2", "check_turn_id" => "123e4567-e89b-12d3-a456-426614174001"
        }
      )
    end

    it "passes a completed Revise turn's revises stamp, never a malformed one" do
      v1 = "123e4567-e89b-12d3-a456-426614174000"
      expect(shown({ type: "turn_completed", turn_id: "t2", revises: { turn_id: v1 } }))
        .to eq("type" => "turn_completed", "turn_id" => "t2", "revises" => { "turn_id" => v1 })
      expect(shown({ type: "turn_completed", turn_id: "t3", revises: { turn_id: "t2" } }))
        .to eq("type" => "turn_completed", "turn_id" => "t3")
    end

    it "passes a Verify turn's verify: true on its end, a boolean only" do
      expect(shown({ type: "turn_completed", turn_id: "t2", verify: true }))
        .to eq("type" => "turn_completed", "turn_id" => "t2", "verify" => true)
      expect(shown({ type: "turn_completed", turn_id: "t3", verify: { quote: "secret" } }))
        .to eq("type" => "turn_completed", "turn_id" => "t3")
    end

    it "passes a Verify fresh verdict's landing with what it checked again, never the child's id" do
      record = {
        anchor: { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "claim" },
        verdict: "confirmed", reason: "supported", by: "p:p_2", check_turn_id: "123e4567-e89b-12d3-a456-426614174009",
        fresh: true, of: "123e4567-e89b-12d3-a456-426614174001", child_id: "secret-child", at: "now"
      }
      expected = {
        "anchor" => { "turn_id" => "123e4567-e89b-12d3-a456-426614174000", "quote" => "claim" },
        "verdict" => "confirmed", "reason" => "supported", "by" => "p:p_2",
        "check_turn_id" => "123e4567-e89b-12d3-a456-426614174009",
        "fresh" => true, "of" => "123e4567-e89b-12d3-a456-426614174001"
      }

      expect(shown({ type: "verdict_recorded", verdict: record })).to eq("type" => "verdict_recorded", "verdict" => expected)
      expect(Samagotchi::Web::NonOwnerReads.verdicts([record], viewer)).to eq([expected])
      expect(shown({ type: "verdict_recorded", verdict: { verdict: "maybe" } })).to be_nil
    end
  end

  describe ".messages" do
    it "keeps prompts and replies with their authors and tool rows; drops notes, steers, automatic input and markers" do
      list = [
        { role: "user", content: "look at docs/plan.md", turn_id: "t1" },
        { role: "assistant", content: "Reading.", parts: { thinking: "plan", tools: [
          { tool: "read", params: "docs/plan.md", output: "BODY", ref: { kind: "file", path: "/home/o/proj/docs/plan.md" } },
          { tool: "memory_read", params: "secrets", output: "MEMORY" }
        ] } },
        { role: "note", content: "deploy frozen", label: "slack" },
        { role: "steer", content: "status?", source: "check-in", step: 1 },
        { role: "user", content: "child report", merged: true, source: "delegate_report" },
        { role: "user", content: "also this", merged: true },
        { role: "empty_answer", content: "", retries: 1 },
        { role: "user", content: "is step 3 safe?", turn_id: "t2", author: "p:p_2", author_name: "Sam", images: [{ file: "/a.png" }] },
        { role: "assistant", content: "Yes.", html: "<p>raw</p>", display_refs: [{ kind: "file", path: "/etc/x" }] },
        { role: "user", content: "fix it", turn_id: "t3", author: "p:p_2", author_name: "Sam", participant_mode: "pair" }
      ]
      expect(described_class.messages(list, viewer)).to eq([
        { "role" => "user", "content" => "look at docs/plan.md", "turn_id" => "t1" },
        { "role" => "assistant", "content" => "Reading.", "tools" => [{ "tool" => "read", "ref" => { "kind" => "file", "path" => "docs/plan.md" } }, { "tool" => "memory_read" }] },
        { "role" => "user", "content" => "also this", "merged" => true },
        { "role" => "user", "content" => "is step 3 safe?", "turn_id" => "t2", "author" => "p:p_2", "author_name" => "Sam", "images" => 1 },
        { "role" => "assistant", "content" => "Yes." },
        { "role" => "user", "content" => "fix it", "turn_id" => "t3", "author" => "p:p_2", "author_name" => "Sam",
          "participant_mode" => "pair" }
      ])
    end

    # MED 5: a private key block the model split over a turn's two assistant
    # messages (a tool call between them) is withheld across them, by core's
    # text guard after this (Bridge::AudienceTextGuard#items): each
    # message is redacted on its own, and the second half carries no BEGIN
    # line. The guard carries the block's state across the turn's assistant
    # messages; the next turn's opening resets it, so a block left open does
    # not withhold into the next turn.
    it "withholds a private key block split across a turn's two assistant messages" do
      list = [
        { role: "user", content: "show me a key", turn_id: "t1" },
        { role: "assistant", content: "Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD" },
        { role: "assistant", content: "REUSD\n-----END RSA PRIVATE KEY-----\ndone" },
        { role: "user", content: "next", turn_id: "t2" },
        { role: "assistant", content: "A new reply\n" }
      ]
      guard = Samagotchi::Bridge::AudienceTextGuard.new(viewer: -> { viewer })
      expect(guard.items(described_class.messages(list, viewer)).map { |m| m["content"] }).to eq(
        ["show me a key", "Here:\n[redacted]\n", "done", "next", "A new reply\n"]
      )
    end
  end

  # messages-edit P4b: the owner's edit forms and refs never reach a
  # participant (their page is unchanged: no chip, no second view).
  describe ".messages, the owner's edit forms" do
    it "passes no ref, no Model's view text and no row form" do
      list = [
        { role: "user", content: "a key sk-1", turn_id: "t1", ref: "#1:abcd", llm: { text: "(edited by redact: masked)\nkey [redacted]" } },
        { role: "assistant", content: "", ref: "step:t1", marks: { "t1" => { kind: "drop", llm: { left_out: true } } },
          parts: { tools: [{ tool: "execute", params: "ls", output: "x", edit: { kind: "drop", llm: { left_out: true } } }] } },
        { role: "assistant", content: "Done.", ref: "#4:beef", llm: { text: "(dropped by the user: n)" } }
      ]
      shown = described_class.messages(list, viewer)
      expect(JSON.generate(shown)).not_to include("ref\":\"#", "llm", "marks", "[redacted]", "dropped by")
      expect(shown.map { |m| m["content"] }).to eq(["a key sk-1", "", "Done."])
    end
  end

  describe ".messages, a Revise stamp" do
    it "passes the turn a prompt revised (the page could draw stacks); never a malformed one" do
      v1 = "123e4567-e89b-12d3-a456-426614174000"
      list = [
        { role: "user", content: "write it", turn_id: v1 },
        { role: "user", content: "shorter", turn_id: "t2", revises: { turn_id: v1 } },
        { role: "user", content: "again", turn_id: "t3", revises: { turn_id: "t2" } }
      ]
      expect(described_class.messages(list, viewer).map { |message| message["revises"] })
        .to eq([nil, { "turn_id" => v1 }, nil])
    end
  end

  describe ".messages, a Verify turn's opening" do
    it "says verify: true (no Revise on its answer), never the quote" do
      claim = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the secret claim" }
      list = [
        { role: "user", content: "check", turn_id: "t1", verify: true },
        { role: "user", content: "check raw", turn_id: "t2", verify: claim },
        { role: "user", content: "plain", turn_id: "t3" },
        { role: "user", content: "bad", turn_id: "t4", verify: { quote: "x" } }
      ]
      shown = described_class.messages(list, viewer)
      expect(shown.map { |message| message["verify"] }).to eq([true, true, nil, nil])
      expect(JSON.generate(shown)).not_to include("the secret claim")
    end
  end

  # A continue's notes hold the owner's messages, folders and tasks
  # (SessionChain::CarryText), and the same as data: from the saved messages
  # on, none of it reaches a participant.
  describe ".messages, the notes of a continued session" do
    it "shows neither their text nor their data" do
      data = { "messages" => [{ "text" => "OWNER-DATA", "at" => nil, "from" => "3fa2c1d0" }], "files" => [{ "path" => "/OWNER-FILE" }] }
      saved = ["work: /OWNER-FOLDER", "said: OWNER-WORDS"].each_with_index.map do |text, index|
        Samagotchi::ContextNote.message(note_id: "n#{index}", text: text, source: "session chain", carried: data)
      end
      saved += [{ role: "user", content: "hello", turn_id: "t1" }, { role: "model", content: "Hi." }]

      shown = described_class.messages(Samagotchi::ParticipantTurns.display(saved, cwd: "/home/o/proj"), viewer)

      expect(shown.map { |message| message["content"] }).to eq(["hello", "Hi."])
      expect(JSON.generate(shown)).not_to match(/OWNER|carried/)
    end
  end

  describe ".messages, a wake turn" do
    it "keeps its start as an automatic turn with no text, so its answer is never the turn before's" do
      list = [
        { role: "user", content: "look", turn_id: "t1" },
        { role: "assistant", content: "Looked." },
        { role: "user", content: "CHILD REPORT body", source: "delegate_report", turn_id: "t2", at: "2026-10-29T10:00:00Z" },
        { role: "assistant", content: "The child is done." },
        { role: "note", content: "DEPLOY FROZEN", label: "slack", turn_start: true, turn_id: "t3" },
        { role: "assistant", content: "Noted the freeze." },
        # A note that starts no turn, a merged report: dropped as before.
        { role: "note", content: "plain note", label: "slack" },
        { role: "user", content: "late report", merged: true, source: "delegate_report" }
      ]
      expect(described_class.messages(list, viewer)).to eq([
        { "role" => "user", "content" => "look", "turn_id" => "t1" },
        { "role" => "assistant", "content" => "Looked." },
        { "role" => "user", "at" => "2026-10-29T10:00:00Z", "content" => "", "automatic" => true, "turn_id" => "t2" },
        { "role" => "assistant", "content" => "The child is done." },
        { "role" => "user", "content" => "", "automatic" => true, "turn_id" => "t3" },
        { "role" => "assistant", "content" => "Noted the freeze." }
      ])
    end
  end

  describe "wall times" do
    it "keeps a prompt's, a reply's and a turn start's `at` (the page's hover and gap dividers), and nothing else of a time" do
      at = "2026-10-24T14:32:05.000+02:00"
      list = [{ role: "user", content: "look", turn_id: "t1", at: at },
              { role: "assistant", content: "Done.", at: at },
              { role: "user", content: "also", merged: true, at: 42 }]
      expect(described_class.messages(list, viewer)).to eq([
        { "role" => "user", "at" => at, "content" => "look", "turn_id" => "t1" },
        { "role" => "assistant", "content" => "Done.", "at" => at },
        { "role" => "user", "content" => "also", "merged" => true }
      ])
      expect(shown({ type: "turn_started", turn_id: "t2", prompt: "go", at: at, started_at: at })).to eq(
        "type" => "turn_started", "turn_id" => "t2", "at" => at, "prompt" => "go"
      )
      expect(described_class.current_turn({ "prompt" => "go", "at" => at, "parts" => [] }, viewer)).to include("at" => at)
    end
  end

  describe ".current_turn" do
    it "shows the turn so far: its prompt, the reply's text, tool rows, and waiting for the owner" do
      turn = { "prompt" => "go", "origin" => { "client_id" => "web:1" }, "pending_question" => { "question" => "Allow?" },
               "parts" => [{ "kind" => "thinking", "text" => "secret plan" }, { "kind" => "text", "text" => "Looking" },
                           { "kind" => "tool", "tool" => "execute", "params" => "env", "status" => "running", "output" => "X" },
                           { "kind" => "input", "text" => "steer" }] }
      expect(described_class.current_turn(turn, viewer)).to eq(
        "prompt" => "go", "text" => "Looking", "tools" => [{ "tool" => "execute", "status" => "running" }], "waiting_for_owner" => true,
        "kind" => "question"
      )
      approval = turn.merge("pending_question" => { "kind" => "approval", "question" => "Allow execute: env?" })
      expect(described_class.current_turn(approval, viewer)).to include("waiting_for_owner" => true, "kind" => "approval")
    end
  end
end
