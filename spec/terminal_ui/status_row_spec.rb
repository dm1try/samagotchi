# frozen_string_literal: true

require "samagotchi/terminal_ui/status_row"
require "samagotchi/children_status"
require_relative "../support/recording_surface"

RSpec.describe Samagotchi::TerminalUI::StatusRow do
  let(:surface) { RecordingSurface.new(columns: 120) }
  let(:row) { described_class.new(surface) }

  around do |example|
    saved = ENV.to_h.slice("SAMAGOTCHI_STATUS_LINE")
    example.run
  ensure
    ENV.delete("SAMAGOTCHI_STATUS_LINE")
    saved.each { |k, v| ENV[k] = v }
  end

  it "shows the model, the parent, ctx, the memories and the mutes, in that order" do
    row.update(model: "m2", default_model: "m1", parent_id: "3f2a1c9e-0000", context: { est_pct: 12.34, bucket: "under20" },
               used_memories: %w[notes], preloaded: %w[notes cli], muted: %w[gh])

    expect(surface.slots[:status]).to eq(["status> model=m2 (default: m1) | ↳ 3f2a1c9e | ctx=12.3% (under20) | mem: notes, cli | muted: gh"])
  end

  it "does not call an active default alias a non-default model" do
    row.update(model: "box:gemma-small", model_alias: "small", default_model: "small")

    expect(surface.slots[:status]).to eq(["status> model=small (box:gemma-small)"])
  end

  it "cuts a row too long for the width at a word, with an ellipsis" do
    narrow = described_class.new(RecordingSurface.new(columns: 41))
    narrow.update(model: "m1", context: { est_pct: 12.34, bucket: "under20" }, used_memories: %w[notes])

    expect(narrow.rows(40)).to eq(["status> model=m1 | ctx=12.3% (under20)…"])
    expect(narrow.rows(34)).to eq(["status> model=m1 | ctx=12.3%…"])
  end

  it "names the served model first when the server served another" do
    row.update(model: "m1", model_alias: "small", default_model: "m1", served: %w[ornith m1])

    expect(surface.slots[:status]).to eq(["status> model=ornith (served; asked small (m1))"])
  end

  describe "a served model (main:served)" do
    it "names the id it runs on from the session state, and follows each generation's id" do
      row.take_state({ model_name: "main:served", model_served: "q4" }, default_model: "main:served")
      expect(surface.slots[:status]).to eq(["status> model=main:served·q4"])

      row.take_event({ type: :generation_completed, requested_model: "q8", served_model: "q8" })
      expect(surface.slots[:status]).to eq(["status> model=main:served·q8"])
    end

    it "follows each generation's id for an alias of main:served (the name its command_ran gave)" do
      row.update(model: "main:served", model_alias: "splash", model_served: "q4")
      expect(surface.slots[:status]).to eq(["status> model=splash (main:served)·q4"])

      row.take_event({ type: :generation_completed, requested_model: "q8", served_model: "q8" })
      expect(surface.slots[:status]).to eq(["status> model=splash (main:served)·q8"])
    end

    it "shows the plain ref for a state without the id (an older worker), and takes no id for another model" do
      row.take_state({ model_name: "main:served" })
      expect(surface.slots[:status]).to eq(["status> model=main:served"])

      row.take_state({ model_name: "main:q4", model_served: nil })
      row.take_event({ type: :generation_completed, requested_model: "q4" })
      expect(row[:model_served]).to be_nil
      expect(surface.slots[:status]).to eq(["status> model=main:q4"])
    end
  end

  it "redraws only when its text changes" do
    row.update(model: "m1")
    row.update(model: "m1", used_memories: [])
    row.update(used_memories: %w[notes])

    expect(surface.events.count { |event| event[0] == :set_slot }).to eq(2)
  end

  it "draws nothing with status.line off" do
    ENV["SAMAGOTCHI_STATUS_LINE"] = "off"
    row.update(model: "m1")

    expect(surface.events).to be_empty
  end

  describe "the title segment" do
    it "shows the session's own title first" do
      row.update(title: "Coordinator", model: "m1", context: { est_pct: 1.0, bucket: "under20" })

      expect(surface.slots[:status]).to eq(["status> Coordinator | model=m1 | ctx=1.0% (under20)"])
    end

    it "shows nothing for it without a title (no first-message fallback)" do
      row.update(title: nil, model: "m1")
      expect(surface.slots[:status]).to eq(["status> model=m1"])

      row.update(title: "  ")
      expect(surface.slots[:status]).to eq(["status> model=m1"])
    end

    it "cuts a long title to TITLE_MAX" do
      row.update(title: "a" * 50, model: "m1")

      expect(surface.slots[:status]).to eq(["status> #{"a" * 31}… | model=m1"])
    end

    it "keeps the title to a third of a narrow row, so the model still shows" do
      narrow = described_class.new(RecordingSurface.new(columns: 46))
      narrow.update(title: "Coordinator of the release", model: "m1")

      expect(narrow.rows(45)).to eq(["status> Coordinator of… | model=m1"])
      expect(narrow.rows(1)).to eq(["s"])
    end
  end

  describe "the children segment" do
    def counts(running: 0, waiting: 0, unreported: 0)
      Samagotchi::ChildrenStatus::Counts.new(running: running, waiting: waiting, unreported: unreported)
    end

    it "follows the parent with the delegates running and waiting (the ones there are)" do
      row.update(model: "m1", parent_id: "3f2a1c9e-0000", children: counts(running: 2, waiting: 1),
                 context: { est_pct: 12.34, bucket: "under20" })

      expect(surface.slots[:status]).to eq(["status> model=m1 | ↳ 3f2a1c9e | ⑂ 2 running · 1 waiting | ctx=12.3% (under20)"])

      row.update(children: counts(waiting: 1, unreported: 2))
      expect(surface.slots[:status]).to eq(["status> model=m1 | ↳ 3f2a1c9e | ⑂ 1 waiting | ctx=12.3% (under20)"])
    end

    it "is hidden without children, or with none running or waiting (unreported replies aren't shown)" do
      row.update(model: "m1", children: nil)
      expect(surface.slots[:status]).to eq(["status> model=m1"])

      row.update(children: counts(unreported: 1))
      expect(surface.slots[:status]).to eq(["status> model=m1"])
    end

    it "draws nothing with status.line off" do
      ENV["SAMAGOTCHI_STATUS_LINE"] = "off"
      row.update(model: "m1", children: counts(running: 1))

      expect(surface.events).to be_empty
      expect(row.enabled?).to be(false)
    end
  end

  describe "#take_state" do
    let(:state) do
      { model_name: "m2", served_model: "ornith", served_model_for: "m2", parent_id: "3f2a1c9e-0000",
        used_memory_names: %w[notes], preloaded_memory_names: %w[cli], muted_memory_names: %w[gh],
        context_status: { est_pct: 12.34, bucket: "under20" } }
    end

    it "shows a session state's model, served model, parent, ctx and memories" do
      row.take_state(state, default_model: "m1")

      expect(surface.slots[:status])
        .to eq(["status> model=ornith (served; asked m2) | ↳ 3f2a1c9e | ctx=12.3% (under20) | mem: notes, cli | muted: gh"])
    end

    it "shows the model alias before its ref from session state" do
      row.take_state(state.merge(model_name: "box:gemma-small", model_alias: "small", served_model: nil))

      expect(surface.slots[:status].first).to start_with("status> model=small (box:gemma-small)")
    end

    it "shows the state's title and follows its clearing" do
      row.take_state(state.merge(title: "Coordinator"), default_model: "m1")
      expect(surface.slots[:status].first).to start_with("status> Coordinator | model=ornith")

      row.take_state(state.merge(title: nil), default_model: "m1")
      expect(surface.slots[:status].first).to start_with("status> model=ornith")
    end

    it "keeps what an older state lacks, but clears the served pair" do
      row.take_state(state.merge(title: "Coordinator"), default_model: "m1")
      row.take_state({ context_status: nil })

      expect(row[:served]).to be_nil
      expect(row[:model]).to eq("m2")
      expect(row[:used_memories]).to eq(%w[notes])
      expect(row[:parent_id]).to eq("3f2a1c9e-0000")
      expect(row[:title]).to eq("Coordinator")
      expect(row[:context]).to eq(est_pct: 12.34, bucket: "under20")
    end
  end

  it "keeps the model asked for when the served one is expected (hosts.<name>.models served:)" do
    row.take_state({ model_name: "work:rr/x", served_model: "fireworks/x", served_model_for: "rr/x", served_expected_by: "work" })
    expect(surface.slots[:status]).to eq(["status> model=work:rr/x"])

    row.take_event({ type: :generation_completed, served_model: "together/x", requested_model: "rr/x", served_expected_by: nil })
    expect(surface.slots[:status]).to eq(["status> model=together/x (served; asked work:rr/x)"])

    row.take_event({ type: :generation_completed, served_model: "baseten/x", requested_model: "rr/x", served_expected_by: "work" })
    expect(surface.slots[:status]).to eq(["status> model=work:rr/x"])
  end

  describe "#take_event" do
    it "takes ctx, the memories used and the served model from turn events" do
      row.update(model: "m1", default_model: "m1")
      row.take_event({ type: :context_status, usage: { estimated_pct: 40.0 }, bucket: "under60" })
      row.take_event({ type: :used_memories_updated, used_memory_names: %w[notes] })
      row.take_event({ type: :generation_completed, served_model: "ornith", requested_model: "m1" })
      row.take_event({ type: :generation_completed })

      expect(surface.slots[:status]).to eq(["status> model=ornith (served; asked m1) | ctx=40.0% (under60) | mem: notes"])
    end

    # Engine#announce_switched_context!: a /model whose window didn't resolve.
    it "clears ctx on a :context_status with usage nil" do
      row.update(model: "m1", default_model: "m1")
      row.take_event({ type: :context_status, usage: { estimated_pct: 40.0 }, bucket: "under60" })
      row.take_event({ type: :context_status, usage: nil, bucket: nil, context_window_tokens: nil })

      expect(surface.slots[:status]).to eq(["status> model=m1"])
    end
  end

  describe "the steer hint" do
    let(:hint) { " · typing goes in at the next step (/cut, /queue)" }

    it "trails the row while a turn runs" do
      row.update(model: "m1", context: { est_pct: 12.34, bucket: "under20" })
      row.take_event({ type: :turn_started })

      expect(surface.slots[:status]).to eq(["status> model=m1 | ctx=12.3% (under20)#{hint}"])
    end

    %i[turn_completed turn_canceled turn_failed].each do |end_type|
      it "goes when the turn ends (#{end_type})" do
        row.update(model: "m1")
        row.take_event({ type: :turn_started })
        row.take_event({ type: end_type })

        expect(surface.slots[:status]).to eq(["status> model=m1"])
      end
    end

    it "is not shown between turns" do
      row.update(model: "m1", used_memories: %w[notes])
      row.take_event({ type: :context_status, usage: { estimated_pct: 1.0 }, bucket: "under20" })

      expect(surface.slots[:status]).to eq(["status> model=m1 | ctx=1.0% (under20) | mem: notes"])
    end

    it "shows for a turn running when the state is taken (an attached TUI joining mid-turn)" do
      row.update(model: "m1", running: true)

      expect(surface.slots[:status]).to eq(["status> model=m1#{hint}"])
    end

    it "is dropped whole first on a narrow terminal, keeping the model and ctx" do
      row.update(model: "m1", context: { est_pct: 12.34, bucket: "under20" })
      row.take_event({ type: :turn_started })
      base = "status> model=m1 | ctx=12.3% (under20)"

      expect(row.rows(base.length + hint.length)).to eq(["#{base}#{hint}"])
      expect(row.rows(base.length + hint.length - 1)).to eq([base])
      expect(row.rows(base.length)).to eq([base])
    end

    it "says nothing on its own with nothing else to show" do
      row.take_event({ type: :turn_started })

      expect(row.rows(120)).to eq([])
    end
  end

  it "refuses a field it doesn't know" do
    expect { row.update(server: "x") }.to raise_error(ArgumentError, /server/)
  end
end
