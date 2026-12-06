# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bridge"
require "samagotchi/session_observer"

# What an audience's writer needs of SSEWriter (docs/internals/audiences.md):
# #close! ends a stream at once (a poisoned generation's writers), and
# project: replaces ClientEvent (an audience's events are already
# projected).
RSpec.describe Samagotchi::Bridge::SSEWriter do
  # Writes go to a pipe nobody reads past the headers: serve! blocks in an
  # idle pop for its heartbeat interval.
  let(:pipe) { IO.pipe }
  let(:io) { pipe.last }

  after { pipe.each { |end_| end_.close unless end_.closed? } }

  def writer(**opts)
    described_class.new(event_log: Samagotchi::SessionObserver.new, ring: Samagotchi::Bridge::RingBuffer.new(capacity: 8),
                        session_id: "s", heartbeat_interval: 15.0, **opts)
  end

  # Measured well under 10 ms; the bound only says "not the heartbeat's
  # 15 s idle pop" (docs/testing.md, Waiting and time, rule 5).
  it "ends a writer blocked in an idle pop at once on #close!, not at its next heartbeat" do
    w = writer
    thread = Thread.new { w.serve!(io) }
    wait_for("the writer subscribed") { w.instance_variable_get(:@handle) }

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    w.close!
    expect(thread.join(1)).to be(thread)
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.5
  ensure
    thread&.kill
  end

  it "writes each event through project:, ClientEvent's projection by default" do
    chunk = { type: :generation_chunk, event_seq: 3, text: "hi", payload: { "x" => 1 } }
    default = StringIO.new
    writer.send(:write_event, default, chunk)
    expect(default.string).not_to include("payload")

    as_is = StringIO.new
    writer(project: ->(event) { event }).send(:write_event, as_is, chunk)
    expect(JSON.parse(as_is.string[/^data: (.*)$/, 1])).to include("payload" => { "x" => 1 })
  end
end
