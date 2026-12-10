# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "samagotchi/session_observer"
require "samagotchi/bridge/file_observers"
require "samagotchi/last_turn"
require "samagotchi/llm/model_result"

# The Bridge's observers that keep a file in the session's folder for chi
# web's hub: one start and one stop for them all.
RSpec.describe Samagotchi::Bridge::FileObservers do
  let(:dir) { Dir.mktmpdir("file-observers-spec") }
  let(:log) { Samagotchi::SessionObserver.new }
  let(:last_turn) { Samagotchi::LastTurn.new(outcome: "completed", ended_at: "2026-12-10T12:01:00.000+00:00") }
  let(:observers) { described_class.new(dir, last_turn: -> { last_turn }) }
  let(:pending) { File.join(dir, Samagotchi::Bridge::PendingCard::FILE) }
  let(:now) { File.join(dir, Samagotchi::Bridge::NowLine::FILE) }

  after { FileUtils.rm_rf(dir) }

  it "clears what a dead worker left as it starts (a done line stays), follows the log, then stops following" do
    File.write(pending, JSON.generate(id: "old", bundle: "check-in"))
    File.write(now, JSON.generate(phase: "running", text: "old step"))
    observers.start(log)
    expect([File.exist?(pending), File.exist?(now)]).to eq([false, false])

    log.notify({ type: :turn_started, turn_id: "t1" })
    log.notify({ type: :turn_completed, turn_id: "t1", result: Samagotchi::LLM::ModelResult.new(text: "Tests pass now.") })
    expect(Samagotchi::Bridge::NowLine.read(dir)).to include(phase: "done", text: "Tests pass now.")

    observers.stop
    log.notify({ type: :turn_started, turn_id: "t2" })
    expect(Samagotchi::Bridge::NowLine.read(dir)).to include(phase: "done")
  end

  it "stops safely before a start, and twice" do
    expect { 2.times { observers.stop } }.not_to raise_error
  end
end
