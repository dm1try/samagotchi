# frozen_string_literal: true

require "spec_helper"
require "support/worker_fixtures"
require "samagotchi/worker_link"
require "tmpdir"
require "stringio"
require "socket"
require "net/http"
require "json"
require "support/task_dirs"
require "support/test_backend"

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "support/bridge_parts"
require "samagotchi/worker_idle_exit"
require "samagotchi/hold_stop"
require "samagotchi/bridge_client"

# Minimal SSE/HTTP client for the bridge integration specs. Talks a raw
# TCP request/response against the in-process bridge so we can read the
# live event-stream incrementally (Net::HTTP blocks on an open stream).
class SSEClient
  attr_reader :events

  def initialize(port, session_id, last_event_id: nil, snapshot: false, client_id: nil, secret: nil)
    @client_id = client_id
    @secret = secret
    @port = port
    @session_id = session_id
    @last_event_id = last_event_id
    @snapshot = snapshot
    @events = []
    @mutex = Mutex.new
    @cv = ConditionVariable.new
    @done = false
  end

  def start
    @socket = TCPSocket.new("127.0.0.1", @port)
    @socket.binmode
    query = @last_event_id ? "?from_seq=#{@last_event_id}" : ""
    query = "?snapshot=1" if @snapshot
    query = "#{query.empty? ? "?" : "#{query}&"}client_id=#{URI.encode_www_form_component(@client_id)}" if @client_id
    @socket.write(
      "GET /session/#{@session_id}/stream#{query} HTTP/1.1\r\n" \
      "Host: 127.0.0.1\r\n" \
      "Connection: close\r\n" \
      "#{"X-Chi-Bridge: #{@secret}\r\n" if @secret}" \
      "User-Agent: bridge-spec\r\n\r\n"
    )
    @status_line, = read_headers(@socket)
    @reader = Thread.new { read_loop }
    self
  end

  def stop
    @done = true
    @socket&.close
    @reader&.join(0.5) # wait-ok: best effort, the reader is killed below if still alive
    @reader&.kill if @reader&.alive?
  rescue StandardError
    nil
  end

  def status_code
    @status_line.to_s.split(" ")[1].to_i
  end

  # Block until +count+ events are visible (or timeout elapses).
  # @return [Array<Hash>] a snapshot of the events seen so far.
  def wait_for(count, timeout: 3)
    wait_until(timeout: timeout) { |events| events.size >= count }
  end

  # Block until the events seen so far satisfy the block (or timeout
  # elapses): a turn's events reach a client on the bridge's own threads,
  # after run_turn has returned.
  # @return [Array<Hash>] a snapshot of the events seen so far.
  def wait_until(timeout: 3)
    deadline = SpecWaiting.mono + Samagotchi::Testing::Waiting.scaled(timeout)
    @mutex.synchronize do
      @cv.wait(@mutex, [deadline - SpecWaiting.mono, 0].max) until yield(@events) || SpecWaiting.mono > deadline
    end
    @events.dup
  end

  def last
    @mutex.synchronize { @events.last }
  end

  private

  def read_loop
    until @done
      event = read_event(@socket)
      break if event.nil?

      raw = event[:data]
      data = raw && !raw.strip.empty? ? JSON.parse(raw) : {}
      @mutex.synchronize do
        @events << { id: event[:id], data: data }
        @cv.broadcast
      end
    end
  rescue StandardError
    nil
  ensure
    @mutex.synchronize { @done = true; @cv.broadcast }
  end

  def read_event(io)
    event = { id: nil, data: nil }
    loop do
      line = io.gets("\n")
      break if line.nil?

      line = line.chomp
      if line.empty?
        # Blank line ends a frame. Only return it if it carried content;
        # otherwise it's a heartbeat / comment block — keep reading.
        return event if event[:id] || event[:data]

        event = { id: nil, data: nil }
        next
      elsif line.start_with?(":")
        next # heartbeat / comment
      elsif line.start_with?("id:")
        event[:id] = line[3..].strip
      elsif line.start_with?("data:")
        event[:data] = (event[:data] || "") + line[5..].strip
      end
    end
    nil
  end

  def read_headers(io)
    status_line = nil
    headers = {}
    loop do
      line = io.gets("\n")
      break if line.nil?

      line = line.chomp
      if status_line.nil?
        status_line = line
      elsif line.empty?
        break
      else
        key, value = line.split(":", 2)
        headers[key.strip.downcase] = value.to_s.strip
      end
    end
    [status_line, headers]
  end
end

# A stand-in socket for SSEWriter unit tests where we can force the writer
# thread's #write to block without touching a real socket.
class ControllableIO
  attr_reader :buffer
  attr_accessor :write_sleep

  def initialize
    @buffer = +""
    @write_sleep = 0.0
    @mutex = Monitor.new
  end

  def write(data)
    @mutex.synchronize { @buffer << data }
    sleep(@write_sleep) if @write_sleep.positive? # sleep-ok: the slow client socket is the behaviour
    data.bytesize
  end

  def flush; end
  def binmode = self

  private

  def mutex
    @mutex ||= Monitor.new
  end
end

RSpec.describe Samagotchi::Bridge do
  include BridgeParts

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  let(:client) { test_client }
  let(:backend) { test_backend }

  def make_engine
    test_engine(backend, client: client)
  end

  def make_session
    Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: Dir.pwd)
  end

  # Stub the kernel to emit a canned set of raw kernel events, then complete.
  def stub_backend_emit(*raw_events)
    allow(backend).to receive(:complete) do |**kwargs|
      cb = kwargs[:on_stream_event]
      raw_events.each { |e| cb.call(e) }
      Samagotchi::LLM::ModelResult.new(
        text: "ok", conversation: [], exhausted: false, pending_tool_calls: false, tool_activity: []
      )
    end
  end

  def run_turn_sync(engine, session, prompt)
    engine.run_turn(session, prompt, on_event: ->(_e) {})
  end

  describe "BoundedQueue" do
    it "returns nil on pop timeout and blocks until an item is pushed" do
      queue = Samagotchi::Bridge::BoundedQueue.new(capacity: 4)
      expect(queue.pop(0.05)).to be_nil
      queue.push(:a)
      expect(queue.pop(0.2)).to eq(:a)
    end

    it "drops the oldest entry when full and records the overflow" do
      queue = Samagotchi::Bridge::BoundedQueue.new(capacity: 2)
      queue.push(:a)
      queue.push(:b)
      queue.push(:c) # overflows, drops :a
      expect(queue.pop(0)).to eq(:b)
      expect(queue.pop(0)).to eq(:c)
      expect(queue.pop(0)).to be_nil
      expect(queue.overflow_dropped?).to be(true)
    end

    it "never blocks the producer even under a slow consumer" do
      queue = Samagotchi::Bridge::BoundedQueue.new(capacity: 2)
      # No consumer at all: a blocking push would hang past the join.
      producer = Thread.new { 1_000.times { |i| queue.push(i) } }
      expect(producer.join(5)).to be(producer)
      expect(queue.overflow_dropped?).to be(true)
    ensure
      producer&.kill
    end
  end

  describe "RingBuffer" do
    it "keeps only the most recent events up to capacity" do
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 3)
      10.times { |i| ring.push(seq: i, data: { n: i }) }
      expect(ring.oldest_seq).to eq(7)
      expect(ring.events_in_range(after_seq: 0, to_seq: 9).map { |e| e[:seq] }).to eq([7, 8, 9])
    end

    it "returns an empty window when replaying from beyond the served window" do
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 3)
      3.times { |i| ring.push(seq: i, data: { n: i }) }
      expect(ring.events_in_range(after_seq: 100, to_seq: 10)).to eq([])
    end
  end

  describe "SSEWriter" do
    it "drops events already served (seq <= reconnect cursor)" do
      event_log = Samagotchi::SessionObserver.new
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 64)
      writer = Samagotchi::Bridge::SSEWriter.new(
        event_log:, ring:, session_id: "s1", last_event_id: "5"
      )
      # seq 3 is before the cursor → dropped; seq 7 after → enqueued.
      writer.call(type: :x, event_seq: 3)
      writer.call(type: :x, event_seq: 7)
      writer.instance_variable_get(:@queue).push(:sentinel)
      # The dropped event never enqueued: only the seq-7 event + sentinel remain.
      expect(writer.instance_variable_get(:@queue).size).to eq(2)
    end

    # MED 4: after a queue overflow the reset is emitted BEFORE any queued
    # payload is written — a payload sitting after the dropped gap (a private
    # key block's body, whose BEGIN line the overflow dropped) must not reach
    # the client ahead of the reset that makes it re-read.
    it "emits the reset before a queued payload after a queue overflow, not after it" do
      event_log = Samagotchi::SessionObserver.new
      allow(event_log).to receive(:event_count).and_return(1)
      writer = Samagotchi::Bridge::SSEWriter.new(
        event_log:, ring: Samagotchi::Bridge::RingBuffer.new(capacity: 64), session_id: "s1",
        max_queue: 1, heartbeat_interval: 0.01, stopped: -> { true }, raw: true
      )
      queue = writer.instance_variable_get(:@queue)
      # Capacity 1: pushing the second event drops the first (the gap) and
      # records the overflow; the survivor is seq 2.
      queue.push({ type: :generation_chunk, event_seq: 1, text: "BEGIN-line" })
      queue.push({ type: :generation_chunk, event_seq: 2, text: "body-after-gap" })
      expect(queue.overflow_dropped?).to be(true)

      io = ControllableIO.new
      writer.send(:drain!, io)

      # The reset comes first; the surviving payload (seq 2, past the
      # snapshot's seq 1) follows it — never the other way round.
      expect(io.buffer.scan(/^event: (.*)\r$/).flatten).to eq(%w[reset generation_chunk])
    end

    it "replays buffered events in (from_seq, snapshot] in order" do
      event_log = Samagotchi::SessionObserver.new
      allow(event_log).to receive(:event_count).and_return(10)
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 64)
      10.times { |i| ring.push(seq: i + 1, data: { type: :k, event_seq: i + 1 }) }

      io = ControllableIO.new
      writer = Samagotchi::Bridge::SSEWriter.new(
        event_log:, ring:, session_id: "s1", last_event_id: "4",
        heartbeat_interval: 0.05
      )
      writer_thread = Thread.new { writer.serve!(io) }
      wait_for("the replay up to seq 10") { io.buffer.include?("id: 10\r\n") } # subscribe + replay complete

      seqs_in_order = %w[5 6 7 8 9 10]
      positions = seqs_in_order.map { |s| io.buffer.index("id: #{s}") }
      expect(positions).not_to include(nil)
      expect(positions).to eq(positions.sort)
      expect(io.buffer).not_to include("id: 4")
      expect(io.buffer).to include("text/event-stream")

      writer_thread.kill
    end

    # The ring holds seqs 5..10. Cursor 4 has seen everything before 5, so it
    # replays; cursor 3 missed seq 4, which is gone, so it resets.
    { "4" => false, "3" => true }.each do |cursor, resets|
      it "#{resets ? "resets" : "replays"} a cursor at #{cursor} when the ring's oldest seq is 5" do
        event_log = Samagotchi::SessionObserver.new
        allow(event_log).to receive(:event_count).and_return(10)
        ring = Samagotchi::Bridge::RingBuffer.new(capacity: 6)
        10.times { |i| ring.push(seq: i + 1, data: { type: :k, event_seq: i + 1 }) }

        io = ControllableIO.new
        writer = Samagotchi::Bridge::SSEWriter.new(
          event_log:, ring:, session_id: "s1", last_event_id: cursor,
          heartbeat_interval: 0.05
        )
        writer_thread = Thread.new { writer.serve!(io) }
        # The last replayed frame, or the reset (which carries the newest id).
        wait_for("the last replayed frame or the reset") { io.buffer.include?("id: 10\r\n") }

        if resets
          expect(io.buffer).to include("event: reset")
          expect(io.buffer).not_to include("id: 5\r\n")
        else
          expect(io.buffer).not_to include("event: reset")
          expect(%w[5 6 7 8 9 10].map { |s| io.buffer.include?("id: #{s}\r\n") }).to all(be true)
        end

        writer_thread.kill
      end
    end

    # A cold connect (no cursor) on a ring that has wrapped would replay from
    # the middle of a turn: it resets like a cursor behind the window.
    { 600 => true, 100 => false }.each do |last, resets|
      it "#{resets ? "resets" : "replays the whole window for"} a cold connect on a ring holding #{last - 255 > 1 ? "345..600" : "1..100"}" do
        event_log = Samagotchi::SessionObserver.new
        allow(event_log).to receive(:event_count).and_return(last)
        ring = Samagotchi::Bridge::RingBuffer.new(capacity: 256)
        last.times { |i| ring.push(seq: i + 1, data: { type: :k, event_seq: i + 1 }) }
        io = ControllableIO.new
        writer = Samagotchi::Bridge::SSEWriter.new(
          event_log:, ring:, session_id: "s1", heartbeat_interval: 0.05
        )
        writer_thread = Thread.new { writer.serve!(io) }
        wait_for("the last frame or the reset") { io.buffer.include?("id: #{last}\r\n") }
        writer_thread.kill

        ids = io.buffer.scan(/^id: (.*)\r$/).flatten
        if resets
          expect(io.buffer.scan(/^event: (.*)\r$/).flatten).to eq(["reset"])
          expect(ids).to eq([last.to_s])
        else
          expect(io.buffer).not_to include("event: reset")
          expect(ids).to eq((1..last).map(&:to_s))
        end
      end
    end

    it "replays a cold connect whole when the ring starts at seq 5 but never evicted" do
      event_log = Samagotchi::SessionObserver.new
      allow(event_log).to receive(:event_count).and_return(8)
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 256)
      (5..8).each { |seq| ring.push(seq:, data: { type: :k, event_seq: seq }) }
      io = ControllableIO.new
      writer = Samagotchi::Bridge::SSEWriter.new(event_log:, ring:, session_id: "s1", heartbeat_interval: 0.05)
      writer_thread = Thread.new { writer.serve!(io) }
      wait_for("the last frame") { io.buffer.include?("id: 8\r\n") }
      writer_thread.kill

      expect(io.buffer).not_to include("event: reset")
      expect(io.buffer.scan(/^id: (.*)\r$/).flatten).to eq(%w[5 6 7 8])
    end

    it "writes heartbeats while its stop check answers false, and ends once it answers true" do
      stop = [false]
      writer = Samagotchi::Bridge::SSEWriter.new(event_log: Samagotchi::SessionObserver.new, ring: Samagotchi::Bridge::RingBuffer.new(capacity: 4),
                                                 session_id: "s1", heartbeat_interval: 0.02, stopped: -> { stop[0] })
      io = ControllableIO.new
      writer_thread = Thread.new { writer.serve!(io) }
      wait_for("two heartbeats") { io.buffer.scan(": ping").size >= 2 }
      expect(writer_thread).to be_alive

      stop[0] = true
      join!(writer_thread, "the serve loop")
      expect(writer_thread).not_to be_alive
    end

    describe "with a worker epoch" do
      # The ring holds seqs 1..10 of the worker whose epoch is "e2".
      def serve_from(cursor)
        event_log = Samagotchi::SessionObserver.new
        allow(event_log).to receive(:event_count).and_return(10)
        ring = Samagotchi::Bridge::RingBuffer.new(capacity: 64)
        10.times { |i| ring.push(seq: i + 1, data: { type: :k, event_seq: i + 1 }) }
        io = ControllableIO.new
        writer = Samagotchi::Bridge::SSEWriter.new(
          event_log:, ring:, session_id: "s1", last_event_id: cursor, epoch: "e2",
          heartbeat_interval: 0.05
        )
        writer_thread = Thread.new { writer.serve!(io) }
        wait_for("the last replayed frame or the reset") { io.buffer.include?("id: 10-e2\r\n") } # the last replayed frame, or the reset's
        writer_thread.kill
        io.buffer
      end

      it "numbers its frames <seq>-<epoch>" do
        expect(serve_from("0").scan(/^id: (.*)\r$/).flatten).to eq((1..10).map { |s| "#{s}-e2" })
      end

      it "replays a cursor from its own epoch" do
        buffer = serve_from("4-e2")
        expect(buffer.scan(/^id: (.*)\r$/).flatten).to eq((5..10).map { |s| "#{s}-e2" })
        expect(buffer).not_to include("event: reset")
      end

      it "resets a cursor from another worker's epoch, although its seq is in the ring" do
        buffer = serve_from("4-e1")
        expect(buffer.scan(/^event: (.*)\r$/).flatten).to eq(["reset"])
        expect(buffer.scan(/^id: (.*)\r$/).flatten).to eq(["10-e2"])
        expect(buffer).to include('"event_id":"10-e2"')
      end

      it "replays a plain numeric cursor as before" do
        expect(serve_from("4").scan(/^id: (.*)\r$/).flatten).to eq((5..10).map { |s| "#{s}-e2" })
      end
    end

    it "does not block the enqueuer while the writer thread is stuck writing" do
      event_log = Samagotchi::SessionObserver.new
      ring = Samagotchi::Bridge::RingBuffer.new(capacity: 64)
      io = ControllableIO.new
      io.write_sleep = 0.02 # simulate a slow / hung client socket
      writer = Samagotchi::Bridge::SSEWriter.new(
        event_log:, ring:, session_id: "s1",
        heartbeat_interval: 0.05
      )
      writer_thread = Thread.new { writer.serve!(io) }
      wait_for("the stream's headers") { io.buffer.include?("text/event-stream") } # subscribe + headers written

      start = mono
      500.times { |i| writer.call(type: :x, event_seq: 10_000 + i) }
      elapsed = mono - start

      # The enqueue path must stay non-blocking even though the writer thread
      # is blocked on the slow socket: 500 blocking writes would take 10 s.
      expect(io.buffer).to include("text/event-stream")
      expect(elapsed).to be < time_bound(4.0, below: 10)

      io.write_sleep = 0
      writer_thread.kill
      writer_thread.join(0.5) rescue nil # wait-ok: killed above, best effort
    end
  end

  describe "POST command/stop" do
    let(:engine) { make_engine }

    def answer(body, **opts)
      bridge = described_class.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: "s1", **opts)
      bridge.send(:handle_command_stop, "s1", body)[1..]
    end

    it "asks the worker about the named command only: 202, 409 when it isn't the one running, 400 without an id" do
      asked = []
      stop = ->(id) { (asked << id).last == "c1" }

      expect(answer('{"command_id":"c1"}', on_command_stop: stop)).to eq([202, { status: "stop_requested", command_id: "c1" }])
      expect(answer('{"command_id":"c2"}', on_command_stop: stop)).to eq([409, { error: "not_running", command_id: "c2" }])
      ["{}", '{"command_id":" "}', "[]", "nope"].each { |body| expect(answer(body, on_command_stop: stop).first).to eq(400), body }
      expect(asked).to eq(%w[c1 c2])
      expect(answer('{"command_id":"c1"}').first).to eq(501)
    end
  end

  describe "POST tasks/stop" do
    let(:engine) { make_engine }
    let(:bridge) { described_class.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: "s1") }

    include TaskDirs

    around { |example| with_task_dir { example.run } }

    def start(command = "sleep 30")
      record, = Samagotchi::Tools::TaskRuntime.create_task(command)
      record.id
    end

    def created_by_tool(id) = "[task_create]\ntask_id: #{id}\nstatus: running"

    def stop(task_id) = bridge.send(:handle_task_stop, "s1", JSON.generate(task_id: task_id))

    before { allow(bridge.instance_variable_get(:@accumulator)).to receive(:current_turn).and_return(nil) }

    it "stops a task an earlier turn of this conversation created, as the user" do
      id = start
      allow(engine).to receive(:messages_checkpoint).and_return([{ role: "tool_response", content: created_by_tool(id) }])

      _, status, body = stop(id)

      expect([status, body]).to eq([200, { status: "stopped", stop_reason: "stopped_by_user", task_id: id }])
      expect(Samagotchi::Tools::TaskRuntime.get_record(id).first).to have_attributes(status: "stopped")
    end

    it "stops a task the running turn created" do
      id = start
      allow(engine).to receive(:messages_checkpoint).and_return([])
      # The part's output as the tool runner emits it: "[task_create]" first.
      turn = { parts: [{ kind: "tool", tool: "task_create", output: "[task_create]\ntask_id: #{id}\nstatus: running" }] }
      allow(bridge.instance_variable_get(:@accumulator)).to receive(:current_turn).and_return(turn)

      expect(stop(id)[1]).to eq(200)
    end

    def handed_over(id) = "#{Samagotchi::Tools::Execute.handed_over_line(120)}\ntask_id: #{id}\nWait for it with task_wait."

    it "stops a task an execute handed over at its limit, this turn's or an earlier one's" do
      earlier = start
      current = start
      allow(engine).to receive(:messages_checkpoint)
        .and_return([{ role: "tool_response", content: "[execute]\n#{handed_over(earlier)}" }])
      turn = { parts: [{ kind: "tool", tool: "execute", output: "[execute]\n#{handed_over(current)}" }] }
      allow(bridge.instance_variable_get(:@accumulator)).to receive(:current_turn).and_return(turn)

      expect([stop(earlier)[1], stop(current)[1]]).to eq([200, 200])
    end

    it "stops a task a gate-corrected task_create started (its ran-as line first)" do
      id = start
      allow(engine).to receive(:messages_checkpoint).and_return([])
      turn = { parts: [{ kind: "tool", tool: "task_create", output: "ran as: task_create command=x\n#{created_by_tool(id)}" }] }
      allow(bridge.instance_variable_get(:@accumulator)).to receive(:current_turn).and_return(turn)

      expect(stop(id)[1]).to eq(200)
    end

    it "answers 404 for a task_id line an execute's command printed, and leaves the task running" do
      id = start
      printed = "[execute]\nstdout:\ntask_id: #{id}\n#{handed_over(id)}\nexit: 0"
      allow(engine).to receive(:messages_checkpoint).and_return([{ role: "tool_response", content: printed }])
      turn = { parts: [{ kind: "tool", tool: "execute", output: printed },
                       { kind: "tool", tool: "task_wait", output: "[task_wait]\ntask_id: #{id}" }] }
      allow(bridge.instance_variable_get(:@accumulator)).to receive(:current_turn).and_return(turn)

      expect(stop(id)[1]).to eq(404)
      expect(Samagotchi::Tools::TaskRuntime.get_record(id).first).to have_attributes(status: "running")
    end

    it "answers 404 for another conversation's task and an unknown one, and leaves them running" do
      foreign = start
      allow(engine).to receive(:messages_checkpoint).and_return([{ role: "user", content: "task_id: #{foreign}" }])

      expect(stop(foreign).drop(1)).to eq([404, { error: "task_not_found", task_id: foreign }])
      expect(stop("20261004120000-0a1b2c3d")[1]).to eq(404)
      expect(Samagotchi::Tools::TaskRuntime.get_record(foreign).first).to have_attributes(status: "running")
    end

    it "answers 409 not_running, with its status, for a task that already ended" do
      id = start("true")
      allow(engine).to receive(:messages_checkpoint).and_return([{ role: "tool_response", content: created_by_tool(id) }])
      wait_for("task #{id} to end", timeout: 10) { Samagotchi::Tools::TaskRuntime.get_record(id).first.status != "running" }

      expect(stop(id).drop(1)).to eq([409, { error: "not_running", status: "completed", task_id: id }])
    end

    it "answers 400 without a task id" do
      expect(bridge.send(:handle_task_stop, "s1", "{}")[1]).to eq(400)
      expect(bridge.send(:handle_task_stop, "s1", "nope")[1]).to eq(400)
    end
  end

  describe "cancel reasons" do
    let(:engine) { make_engine }
    let(:bridge) { described_class.new(engine: engine, **bridge_parts(engine), state_dir: Dir.mktmpdir, session_id: "s1") }

    let(:turn_state) { engine.turn_state }

    before do
      allow(turn_state).to receive(:running?).and_return(true)
      allow(turn_state).to receive(:controller).and_return(double)
      allow(turn_state).to receive(:cancel!).and_return(true)
    end

    def cancel_with(reason)
      bridge.send(:handle_cancel, "s1", JSON.generate(reason: reason))
    end

    it "passes a reason the clients send" do
      cancel_with("ctrl_c")
      cancel_with("user")
      cancel_with("session_stopped")
      expect(turn_state).to have_received(:cancel!).with(:ctrl_c, turn_id: nil)
      expect(turn_state).to have_received(:cancel!).with(:user, turn_id: nil)
      expect(turn_state).to have_received(:cancel!).with(:session_stopped, turn_id: nil)
    end

    it "turns any other reason into :manual instead of a new symbol" do
      _, status, body = cancel_with("made_up_#{SecureRandom.hex(4)}")
      expect(status).to eq(202)
      expect(body[:reason]).to eq("manual")
      expect(turn_state).to have_received(:cancel!).with(:manual, turn_id: nil)
    end

    it "hands the turn id to the turn state when the client names one" do
      bridge.send(:handle_cancel, "s1", JSON.generate(reason: "user", turn_id: "t1"))
      expect(turn_state).to have_received(:cancel!).with(:user, turn_id: "t1")
    end

    it "answers 409 turn_mismatch when the running turn is not the one named" do
      allow(turn_state).to receive(:cancel!).and_return(:turn_mismatch)
      _, status, body = bridge.send(:handle_cancel, "s1", JSON.generate(reason: "user", turn_id: "t0"))
      expect(status).to eq(409)
      expect(body[:error]).to eq("turn_mismatch")
    end
  end

  describe "integration" do
    # A folder inside its own temp dir: the guardrails log and the saved runs
    # sit beside the sessions dir, and beside a bare mktmpdir is the machine's
    # shared tmp, which outlives the run.
    let(:state_dir) { File.join(Dir.mktmpdir, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }

    include WorkerFixtures

    before do
      @bridge = nil
      @clients = []
      @threads_before = Thread.list
      # The bridge serves real HTTP; other suites may enable WebMock, which
      # would block the POST/state/OPTIONS requests. Allow real connections
      # for these integration examples only.
      WebMock.allow_net_connect! if defined?(WebMock)
    end

    after do
      @bridge&.stop
      @clients.each(&:stop)
      join_bridge_threads
    ensure
      WebMock.disable_net_connect! if defined?(WebMock)
    end

    # Bridge#stop kills its connection threads and gives its accept loop 2 s;
    # neither is joined to the end, so one may still be dying when the next
    # example (or the suite's leftover report) looks. Join this example's.
    def join_bridge_threads
      (Thread.list - @threads_before).each do |thread|
        if Samagotchi::BackgroundThread.info(thread)&.name == "bridge-accept"
          join!(thread, "the bridge's accept loop")
        elsif thread.inspect.include?("bridge/accept_loop.rb:")
          join_connection(thread)
        end
      end
    end

    # A connection that died of its own error is gone, which is all the join
    # is for; one still running after the deadline fails the example.
    def join_connection(thread)
      join!(thread, "a bridge connection")
    rescue Samagotchi::Testing::Waiting::TimedOut
      raise
    rescue StandardError # degrade-ok: the connection's own error ended it; the example asserted what it tests
      nil
    end

    def start_bridge(input_format: nil, on_input: nil, on_command: nil, on_exit_request: nil, exit_discards: nil,
                     exit_stopped: nil, on_holds: nil, on_holds_stop: nil, on_activity: nil, heartbeat_interval: 0.2,
                     private_wait: Samagotchi::PrivateRun::WAIT)
      @engine = make_engine
      @session = make_session
      hold_worker(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir))
      @bridge = described_class.new(
        engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id,
        heartbeat_interval: heartbeat_interval, input_format: input_format, on_input: on_input, on_command: on_command,
        on_exit_request: on_exit_request, exit_discards: exit_discards, exit_stopped: exit_stopped,
        on_holds: on_holds, on_holds_stop: on_holds_stop, on_activity: on_activity, private_wait: private_wait
      )
      @bridge.start
      sidecar = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")
      @bridge_port, @bridge_secret = JSON.parse(File.read(sidecar)).values_at("port", "secret")
    end

    it "labels the auto-allow's saved run too, strong" do
      start_bridge
      log = Samagotchi::SystemOne::Log.new(dir: Samagotchi::Guardrails::Approvals.dir_for(state_dir))
      id = log.judgment(id: "approvals.allow/run-1", session_id: @session.id, rule: "git-push", decision: "auto", p: 0.97)
      client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)

      expect(client.mark_system_one_wrong(judgment_id: id).status).to eq(200)
      lines = Samagotchi::SystemOne::RunsStore.new(File.dirname(state_dir)).lines("approvals.allow")
      expect(lines.first).to include("run_id" => id, "value" => "should_have_asked", "by" => "user", "strength" => "strong")
    end

    it "labels a call your message approved, which takes it out of the rule's record" do
      start_bridge
      log = Samagotchi::SystemOne::Log.new(dir: Samagotchi::Guardrails::Approvals.dir_for(state_dir))
      ids = Array.new(5) do
        log.judgment(session_id: @session.id, rule: "git-push", decision: "auto", via: "message", p: 0.93, asked_p: 0.97, message_approval: "on")
      end
      record = -> { Samagotchi::SystemOne::Record.new(log.entries, rule: "git-push") }
      expect(record.call.qualifies?(threshold: 0.8, min_record: 5)).to be true
      client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)

      expect(client.mark_system_one_wrong(judgment_id: ids.last).status).to eq(200)
      expect(record.call.qualifies?(threshold: 0.8, min_record: 5)).to be false
      expect(record.call.short?(threshold: 0.8, min_record: 5)).to be false
    end

    it "labels this session's System 1 auto-allow and returns 404 for an unknown judgment" do
      start_bridge
      log = Samagotchi::SystemOne::Log.new(dir: Samagotchi::Guardrails::Approvals.dir_for(state_dir))
      id = log.judgment(session_id: @session.id, rule: "git-push", decision: "auto", p: 0.97)
      other = log.judgment(session_id: "another-session", rule: "git-push", decision: "auto", p: 0.97)
      client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)

      response = client.mark_system_one_wrong(judgment_id: id)
      unknown = client.mark_system_one_wrong(judgment_id: "unknown")
      another_session = client.mark_system_one_wrong(judgment_id: other)

      expect(response.status).to eq(200)
      expect(response.json).to include("status" => "labelled", "id" => id)
      expect(log.entries.find { |entry| entry["id"] == id }["answer"]).to eq("should_have_asked")
      expect(unknown.status).to eq(404)
      expect(unknown.json).to include("error" => "unknown_judgment")
      expect(another_session.status).to eq(404)
    end

    it "does not write the unused input_format to the sidecar" do
      start_bridge
      sidecar = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")
      expect(JSON.parse(File.read(sidecar))).not_to have_key("input_format")
      @bridge.stop

      @bridge = described_class.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id, input_format: 2).start
      expect(JSON.parse(File.read(sidecar))).not_to have_key("input_format")
    end

    it "writes the client's ids into the queued input" do
      start_bridge(input_format: 2)
      id = "123e4567-e89b-12d3-a456-426614174000"
      _, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "hi", client_id: "web:tab-1", enqueued_id: id))

      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      queued = Dir.glob(File.join(input_dir, "*.json"))
      expect(queued.map { |f| JSON.parse(File.read(f)) }).to eq([
        { "prompt" => "hi", "client_id" => "web:tab-1", "enqueued_id" => id }
      ])
      expect(resp["enqueued_id"]).to eq(id)
    end

    it "makes an id when an older or malformed client does not send a valid one" do
      start_bridge
      status, missing = post_turn(JSON.generate(session_id: @session.id, prompt: "older client"))
      status2, invalid = post_turn(JSON.generate(session_id: @session.id, prompt: "malformed id", enqueued_id: "../bad"))

      expect([status, status2]).to eq([202, 202])
      expect(missing["enqueued_id"]).to match(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)
      expect(invalid["enqueued_id"]).to match(/\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/)
      expect([missing["enqueued_id"], invalid["enqueued_id"]].uniq.size).to eq(2)
    end

    it "returns the original ack for a repeated id without writing or announcing another input" do
      start_bridge
      seen = []
      @engine.subscribe(observer: ->(event) { seen << event if event[:type] == :turn_enqueued })
      id = "123e4567-e89b-12d3-a456-426614174000"
      allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:waits)
      allow(@engine).to receive(:steer_cut_after).and_return(60)
      body = JSON.generate(session_id: @session.id, prompt: "first", enqueued_id: id, client_id: "web:tab-1", delivery: "cut")
      first_status, first = post_turn(body)
      second_status, second = post_turn(body)

      expect([first_status, second_status]).to eq([202, 202])
      expect(first).to include("delivery" => "cut", "cut" => "waits", "cut_after" => 60)
      expect(second).to eq(first.merge("known" => true, "state" => "queued"))
      expect(Dir.glob(File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input", "*.json")).size).to eq(1)
      expect(seen.map { |event| event[:enqueued_id] }).to eq([id])
    end

    it "refuses a repeated enqueued id with a different prompt" do
      start_bridge
      id = "123e4567-e89b-12d3-a456-426614174000"
      post_turn(JSON.generate(session_id: @session.id, prompt: "first", enqueued_id: id))

      status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "different", enqueued_id: id))

      expect([status, body]).to eq([409, { "error" => "enqueued_id_conflict",
                                           "detail" => "this message's id was already used for a different one, so it was not sent" }])
      expect(Dir.glob(File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input", "*.json")).size).to eq(1)
    end

    it "keeps a valid verify anchor in the queued input" do
      start_bridge(input_format: 2)
      verify = { turn_id: "123e4567-e89b-12d3-a456-426614174000", quote: "the claim" }
      post_turn(JSON.generate(session_id: @session.id, prompt: "check", verify: verify))

      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      queued = Dir.glob(File.join(input_dir, "*.json")).map { |file| JSON.parse(File.read(file)) }
      expect(queued.first["verify"]).to eq("turn_id" => verify[:turn_id], "quote" => verify[:quote])
    end

    it "keeps an ask's reply_for in the queued input, as its own turn (a queue), and names the feature" do
      start_bridge(input_format: 2)
      voice = { "formatting" => "plain", "room" => "short", "choices" => 3, "detail" => false }
      post_turn(JSON.generate(session_id: @session.id, prompt: "status?", reply_for: voice))

      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      queued = Dir.glob(File.join(input_dir, "*.json")).map { |file| JSON.parse(File.read(file)) }
      expect(queued.map { |input| input.values_at("reply_for", "delivery") }).to eq([[voice, "queue"]])
      expect(Samagotchi::SessionInbox.turn_end_data?(queued.first)).to be(true)
      expect(described_class::FEATURES).to include(Samagotchi::ReplyFor::FEATURE)
    end

    it "keeps a valid Revise draft in the queued input, and drops a malformed one" do
      start_bridge(input_format: 2)
      revises = { turn_id: "123e4567-e89b-12d3-a456-426614174000" }
      post_turn(JSON.generate(session_id: @session.id, prompt: "shorter", revises: revises))
      post_turn(JSON.generate(session_id: @session.id, prompt: "again", revises: { turn_id: "v1" }))

      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      queued = Dir.glob(File.join(input_dir, "*.json")).map { |file| JSON.parse(File.read(file)) }
      expect(queued.map { |input| [input["prompt"], input["revises"]] })
        .to contain_exactly(["shorter", { "turn_id" => revises[:turn_id] }], ["again", nil])
    end

    it "keeps a turn's no_interrupt (--no-interrupt) in the queued input" do
      start_bridge(input_format: 2)
      post_turn(JSON.generate(session_id: @session.id, prompt: "long", client_id: "tui:1", no_interrupt: true))
      post_turn(JSON.generate(session_id: @session.id, prompt: "short", client_id: "tui:1", no_interrupt: "yes"))

      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      queued = Dir.glob(File.join(input_dir, "*.json")).sort.map { |f| JSON.parse(File.read(f)) }
      expect(queued.map { |q| [q["prompt"], q["no_interrupt"]] }).to eq([["long", true], ["short", nil]])
    end

    describe "a message for a running turn (SteerCut#cut_for_steer)" do
      def post(prompt, client_id, delivery: nil)
        body = { session_id: @session.id, prompt: prompt, client_id: client_id }
        body[:delivery] = delivery
        post_turn(JSON.generate(body))
      end

      it "asks the engine to cut only when the message asks for it (delivery cut), with the sender's source" do
        start_bridge(input_format: 2, on_command: ->(_) {})
        allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now)

        post("from the web", "web:tab-1")
        post("from chi send", "cli:send", delivery: "cut")
        post("from the parent", "delegate:abcd1234")
        post("from a plugin", "plugin", delivery: "cut")

        expect(@engine.steer_cut).to have_received(:cut_for_steer).with("chi_send", epoch: 0).ordered
        expect(@engine.steer_cut).to have_received(:cut_for_steer).with("plugin_send", epoch: 0).ordered
        expect(@engine.steer_cut).to have_received(:cut_for_steer).twice
      end

      it "acks the delivery it applied, and the cut's outcome" do
        start_bridge(input_format: 2, on_command: ->(_) {})
        allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now, :waits, :off)
        allow(@engine).to receive(:steer_cut_after).and_return(60)

        _, plain = post("from the web", "web:tab-1")
        _, cut_now = post("cut it", "web:tab-1", delivery: "cut")
        _, cut_waits = post("cut later", "web:tab-1", delivery: "cut")
        _, cut_off = post("can't cut", "web:tab-1", delivery: "cut")

        expect(plain).to include("delivery" => "next_step")
        expect(plain).not_to have_key("cut")
        expect(plain).not_to have_key("cut_after")
        expect(cut_now).to include("delivery" => "cut", "cut" => "now")
        expect(cut_now).not_to have_key("cut_after")
        expect(cut_waits).to include("delivery" => "cut", "cut" => "waits", "cut_after" => 60)
        expect(cut_off).to include("delivery" => "cut", "cut" => "off")
        expect(cut_off).not_to have_key("cut_after")
      end

      it "takes an unknown delivery as the default, which never cuts" do
        start_bridge(input_format: 2, on_command: ->(_) {})
        allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now)

        _, resp = post("from the web", "web:tab-1", delivery: "whenever")

        expect(resp).to include("delivery" => "next_step")
        expect(@engine.steer_cut).not_to have_received(:cut_for_steer)
      end

      it "does not for a command, an input with images, or an input it could not queue" do
        start_bridge(input_format: 2, on_command: ->(_) {})
        allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now)

        post("/model x", "cli:send", delivery: "cut")
        allow(Samagotchi::ImageStore).to receive(:check_refs).and_return([{ "id" => "a" * 32 }])
        post("look", "web:tab-1", delivery: "cut")
        allow(Samagotchi::ImageStore).to receive(:check_refs).and_return([])
        allow(@bridge).to receive(:enqueue_turn).and_return(false)
        expect(post("lost", "web:tab-1", delivery: "cut").first).to eq(500)

        expect(@engine.steer_cut).not_to have_received(:cut_for_steer)
      end
    end

    it "writes a discoverable port sidecar on start, with the chi version it runs, its features and its epoch" do
      start_bridge
      expect(@bridge_port).to be > 0
      expect(Samagotchi::Bridge::FEATURES).to include(Samagotchi::VerifyAnchor::FEATURE, Samagotchi::ReviseAnchor::FEATURE, "objectives_track",
                                                      "participant_revise")
      sidecar = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")
      expect(JSON.parse(File.read(sidecar)))
        .to include("version" => Samagotchi::VERSION, "features" => Samagotchi::Bridge::FEATURES, "epoch" => @bridge.epoch)
    end

    it "binds its port before it writes the sidecar, so a client that reads the file can connect" do
      reachable = []
      allow(Samagotchi::AtomicFile).to receive(:write).and_wrap_original do |original, path, content, **opts|
        if File.basename(path) == Samagotchi::WorkerSidecar::FILE
          port = JSON.parse(content)["port"]
          reachable << [port, begin
            TCPSocket.new("127.0.0.1", port).close
            true
          rescue SystemCallError
            false
          end]
        end
        original.call(path, content, **opts)
      end

      start_bridge

      expect(reachable).to eq([[@bridge_port, true]])
    end

    it "writes its process's pid and the sidecar protocol" do
      start_bridge
      sidecar = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")
      expect(JSON.parse(File.read(sidecar))).to include("pid" => Process.pid, "protocol" => Samagotchi::WorkerLink::PROTOCOL)
    end

    it "names the chi it runs in its snapshot (an attaching terminal compares it with its own)" do
      start_bridge
      expect(@bridge.snapshot).to include(chi_version: Samagotchi::VERSION)
    end

    describe "#stop" do
      def sidecar
        File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "bridge.json")
      end

      it "removes its sidecar" do
        start_bridge
        @bridge.stop
        expect(File.exist?(sidecar)).to be(false)
      end

      it "keeps a sidecar that another worker's bridge rewrote" do
        start_bridge
        File.write(sidecar, JSON.generate("port" => @bridge_port + 1, "session_id" => @session.id))
        @bridge.stop
        expect(JSON.parse(File.read(sidecar))["port"]).to eq(@bridge_port + 1)
      end

      it "keeps a sidecar another Bridge wrote on the same port (its epoch differs)" do
        start_bridge
        File.write(sidecar, JSON.generate("port" => @bridge_port, "session_id" => @session.id, "epoch" => "someone-else"))
        @bridge.stop
        expect(JSON.parse(File.read(sidecar))["epoch"]).to eq("someone-else")
      end

      it "keeps a sidecar that carries no epoch" do
        start_bridge
        File.write(sidecar, JSON.generate("port" => @bridge_port, "session_id" => @session.id))
        @bridge.stop
        expect(File.exist?(sidecar)).to be(true)
      end

      it "can be called twice" do
        start_bridge
        @bridge.stop
        expect { @bridge.stop }.not_to raise_error
      end

      # A post that enqueued but got no reply looks failed to the web, which
      # would queue the prompt again from the input file.
      it "lets a turn post it is answering finish before it closes" do
        start_bridge(input_format: 2)
        enqueued = Queue.new
        # The prompt is queued; the reply hasn't gone out yet.
        allow(@bridge).to receive(:write_json).and_wrap_original do |original, *args|
          enqueued << true
          # sleep-ok: the reply still going out while stop runs (stop must wait for it)
          sleep(0.3)
          original.call(*args)
        end
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
        post = Thread.new { client.post_turn(prompt: "hi") }

        enqueued.pop
        @bridge.stop

        expect(post.value.status).to eq(202)
      end

      # The worker leaving closes the intake with the event log held, then
      # stops once it let go (Worker#leave_idle): a turn post that waited
      # on the log is dropped unanswered, as #stop's kill did, and #stop
      # doesn't spin out the request grace on it.
      it "drops a turn post that waited on the event log while the intake closed, without the grace" do
        stub_const("Samagotchi::Bridge::REQUEST_GRACE_SECONDS", 30)
        start_bridge(input_format: 2)
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
        post = nil
        @engine.synchronize_events do
          post = Thread.new { client.post_turn(prompt: "hi") }
          post.report_on_exception = false
          # The post's connection thread, its request read, waits on the event log.
          wait_for("the post's connection thread to wait on the event log") do
            @bridge.instance_variable_get(:@connection_threads).any? { |t| t[:bridge_answering] && t.status == "sleep" }
          end
          @bridge.close_intake
        end

        started = mono
        @bridge.stop

        expect(mono - started).to be < time_bound(5, below: 30) # not the full 30 s grace
        # No reply: the client reads an empty answer or a reset, never a 202.
        reply = begin
          post.value
        rescue StandardError => e
          e
        end
        expect(reply).not_to have_attributes(status: 202)
        inbox = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), Samagotchi::SessionInbox::INPUT_DIR)
        expect(Dir.glob(File.join(inbox, "*"))).to be_empty
      end

      it "doesn't wait on an open stream" do
        # A long request grace: waiting on the stream would take all of it.
        stub_const("Samagotchi::Bridge::REQUEST_GRACE_SECONDS", 30)
        start_bridge
        @clients << SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
        wait_for("the stream to open") { @bridge.open_streams == 1 }

        started = mono
        @bridge.stop
        # Not the request grace nor the stream. Wide for a loaded CI runner.
        expect(mono - started).to be < time_bound(10, below: 30)
      end

      # Closing the listen socket doesn't cut the acceptor's IO.select short
      # on Linux (macOS wakes it at once): #close_intake wakes it itself,
      # rather than leaving it to the select's 0.5 s timeout.
      it "ends the acceptor at once when the intake closes" do
        start_bridge
        acceptor = @bridge.instance_variable_get(:@accept_thread)
        @bridge.close_intake
        expect(acceptor.join(0.3)).to be(acceptor)
      end

      # Worker#teardown closes the intake on every way out, also after a
      # leave path already stopped the Bridge (its socket and wake pipe closed).
      it "closes its intake again after #stop without raising" do
        start_bridge
        @bridge.stop

        expect { @bridge.close_intake }.not_to raise_error
        expect(@bridge).to be_stopped
      end

      # A client reconnecting as its stream ends (chi web's proxy reads the
      # sidecar for the port) must not be sent to this Bridge's closed port.
      it "removes its sidecar before it ends an open stream" do
        stub_const("Samagotchi::Bridge::REQUEST_GRACE_SECONDS", 30)
        start_bridge
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
        sock, status = client.connect_stream(timeout: 5)
        expect(status).to eq(200)
        sidecar_at_end = Thread.new do
          loop { sock.readpartial(4096) }
        rescue IOError, SystemCallError
          File.exist?(sidecar)
        ensure
          sock.close rescue nil
        end
        wait_for("the stream to open") { @bridge.open_streams == 1 }

        @bridge.stop
        expect(sidecar_at_end.value).to be(false)
      end
    end

    describe "client tracking" do
      it "counts the open streams" do
        start_bridge
        expect(@bridge.open_streams).to eq(0)

        client = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
        @clients << client
        wait_for("the stream to open") { @bridge.open_streams == 1 }

        client.stop
        # The writer's watcher reads the hang-up.
        wait_for("the closed stream to be uncounted") { @bridge.open_streams.zero? }
      end

      # A detached TUI's stream must not hold the worker up for a /exit
      # from the next one (tui:<pid> differs) until a heartbeat fails.
      it "stops counting a closed stream at once, not at its next heartbeat" do
        start_bridge(heartbeat_interval: 30)
        gone = SSEClient.new(@bridge_port, @session.id, client_id: "tui:1", secret: @bridge_secret).start
        @clients << gone
        wait_for("the stream to open") { @bridge.open_streams == 1 }

        gone.stop

        wait_for("the closed stream to be uncounted") { @bridge.open_streams.zero? }
        expect(@bridge.open_streams_except("tui:2")).to eq(0)
      end

      it "counts the streams of everyone but a given client" do
        start_bridge
        own = SSEClient.new(@bridge_port, @session.id, client_id: "tui:1", secret: @bridge_secret).start
        @clients << own
        wait_for("the stream to open") { @bridge.open_streams == 1 }
        expect(@bridge.open_streams_except("tui:1")).to eq(0)
        expect(@bridge.open_streams_except("tui:2")).to eq(1)
        expect(@bridge.open_streams_except(nil)).to eq(1)

        # A reconnect overlapping the old stream, and a web tab (no client_id).
        @clients << SSEClient.new(@bridge_port, @session.id, client_id: "tui:1", secret: @bridge_secret).start
        web = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
        @clients << web
        wait_for("three open streams") { @bridge.open_streams == 3 }
        expect(@bridge.open_streams_except("tui:1")).to eq(1)

        web.stop
        wait_for("the web tab's stream to be uncounted") { @bridge.open_streams == 2 }
        expect(@bridge.open_streams_except("tui:1")).to eq(0)

        own.stop
        wait_for("the old stream to be uncounted") { @bridge.open_streams == 1 }
        expect(@bridge.open_streams_except("tui:1")).to eq(0)
        expect(@bridge.open_streams_except("tui:2")).to eq(1)
      end

      it "counts the streams of the clients whose id has a prefix (a web tab's, naming none, is no terminal's)" do
        start_bridge
        @clients << SSEClient.new(@bridge_port, @session.id, client_id: "tui:1", secret: @bridge_secret).start
        @clients << SSEClient.new(@bridge_port, @session.id, client_id: "tui:2", secret: @bridge_secret).start
        @clients << SSEClient.new(@bridge_port, @session.id, client_id: "web:1", secret: @bridge_secret).start
        web = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
        @clients << web
        wait_for("four open streams") { @bridge.open_streams == 4 }
        expect(@bridge.open_streams_of(Samagotchi::ClientId::TUI_PREFIX)).to eq(2)
        expect(@bridge.open_streams_of(Samagotchi::ClientId::WEB_PREFIX)).to eq(1)

        @clients.first.stop
        wait_for("the terminal's stream to be uncounted") { @bridge.open_streams == 3 }
        expect(@bridge.open_streams_of(Samagotchi::ClientId::TUI_PREFIX)).to eq(1)
      end

      it "notes client activity on a request and when a stream closes" do
        start_bridge
        before = @bridge.last_client_activity_at
        get_state
        after_request = @bridge.last_client_activity_at
        expect(after_request).to be > before

        client = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
        wait_for("the stream to open") { @bridge.open_streams == 1 }
        client.stop
        wait_for("the closed stream to be uncounted") { @bridge.open_streams.zero? }
        expect(@bridge.last_client_activity_at).to be > after_request
      end

      it "notes no activity for a refused request: an older chi web's polls don't keep the worker up" do
        start_bridge
        before = @bridge.last_client_activity_at
        [{}, { "X-Chi-Bridge" => "f" * 64 }, { "X-Chi-Bridge" => @bridge_secret, "Origin" => "null" }].each do |headers|
          res = Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/state"), headers)
          expect(res.code).to eq("403")
        end
        wait_for("the refused connections to end") { @bridge.instance_variable_get(:@connection_threads).none?(&:alive?) }

        expect(@bridge.last_client_activity_at).to eq(before)
      end

      it "serves and logs a thread snapshot without noting client activity" do
        log = File.join(Dir.mktmpdir, "chi.log")
        Samagotchi::Log.configure(path: log, level: :info, stderr: false)
        start_bridge
        before = @bridge.last_client_activity_at
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)

        status, snapshot = client.get("threads")

        expect(status).to eq(200)
        expect(snapshot).to include("total", "groups")
        expect(@bridge.last_client_activity_at).to eq(before)
        records = File.open(log) do |io|
          Samagotchi::LogLine.each_record(io).select { |entry| entry.tag == "bridge" && entry.event == "threads_read" }
        end
        expect(records.size).to eq(1)
        record = records.first
        expect(JSON.parse(record.payload)).to eq(snapshot)
      end

      it "refuses a thread snapshot without the Bridge secret" do
        start_bridge
        before = @bridge.last_client_activity_at
        uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/threads")

        response = Net::HTTP.get_response(uri)
        wait_for("the refused thread request to end") do
          @bridge.instance_variable_get(:@connection_threads).none?(&:alive?)
        end

        expect(response.code).to eq("403")
        expect(@bridge.last_client_activity_at).to eq(before)
      end

      it "ignores a bare connect that sends no request (a load balancer's health check)" do
        start_bridge
        before = @bridge.last_client_activity_at
        TCPSocket.new("127.0.0.1", @bridge_port).close
        # The probe's connection thread read no request and ended: it noted nothing.
        threads = -> { @bridge.instance_variable_get(:@connection_threads) }
        wait_for("the probe's connection to end") { threads.call.any? && threads.call.none?(&:alive?) }
        expect(@bridge.last_client_activity_at).to eq(before)
      end
    end

    it "streams every event type with a monotonic event_seq + id (via replay from a cold connect)" do
      start_bridge
      # Drive a turn first so the shared capture observer fills the ring.
      stub_backend_emit({ type: :generation_started, iteration: 1 },
                        { type: :generation_completed, iteration: 1, content: "hi" })
      run_turn_sync(@engine, @session, "hi")

      # Connect with no cursor → replays the whole served window.
      client = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
      @clients = [client]
      events = client.wait_for(4, timeout: 3)

      types = events.map { |e| e[:data]&.fetch("type", nil) }
      expect(types.first).to eq("turn_started")
      expect(types).to include("generation_started", "generation_completed")
      expect(types.last).to eq("turn_completed")
      seqs = events.map { |e| e[:data]&.fetch("event_seq", nil) }.compact
      expect(seqs.first).not_to be_nil
      expect(seqs).to eq(seqs.sort)
    end

    # A stream's writer subscribes after the Bridge's own observers: the
    # accumulator's hook has written the turn's drawing when the end event
    # reaches it (TurnDrawings).
    it "has the turn's drawing on disk before a stream gets the end event" do
      start_bridge
      allow(backend).to receive(:complete) do |messages:, **|
        Samagotchi::LLM::ModelResult.new(text: "ok", conversation: messages + [{ role: "model", content: "ok" }], exhausted: false,
                                         pending_tool_calls: false, tool_activity: [])
      end
      path = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), Samagotchi::Bridge::TurnDrawings::FILE)
      seen = nil
      @engine.subscribe(observer: ->(event) { seen = File.exist?(path) if event[:type] == :turn_completed })

      run_turn_sync(@engine, @session, "hi")

      expect(seen).to be(true)
      line = Samagotchi::Bridge::TurnDrawings.read(File.dirname(path)).fetch(0)
      expect(Samagotchi::Bridge::TurnDrawings.valid([line], @session.messages)).to eq([line])
      expect(line.drawing).to include("prompt" => "hi")
    end

    describe "the snapshot's last_turn_drawing (an attaching TUI draws the last turn from it)" do
      def answer_turns
        allow(backend).to receive(:complete) do |messages:, **|
          Samagotchi::LLM::ModelResult.new(text: "ok", conversation: messages + [{ role: "model", content: "ok" }], exhausted: false,
                                           pending_tool_calls: false, tool_activity: [])
        end
      end

      def drawings_path = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), Samagotchi::Bridge::TurnDrawings::FILE)

      it "carries the last exchange's line, not unfolded, in the snapshot and over GET snapshot" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")

        drawn = @bridge.snapshot.fetch(:last_turn_drawing)
        expect(drawn.keys).to eq(%i[drawing end])
        expect(drawn[:drawing]).to include("prompt" => "hi", "parts" => an_instance_of(Array))
        expect(drawn[:end]).to include("type" => "turn_completed")
        body = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("snapshot")
        expect(body["snapshot"]["last_turn_drawing"]).to eq(JSON.parse(JSON.generate(drawn)))
      end

      it "is absent before any turn and after a rollback, and stays when a later message follows the turn (a Continue's note)" do
        start_bridge
        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)
        answer_turns
        before = @engine.messages_checkpoint
        run_turn_sync(@engine, @session, "hi")
        after = @engine.messages_checkpoint
        expect(@bridge.snapshot).to have_key(:last_turn_drawing)

        @engine.rollback_to(before)
        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)

        @engine.rollback_to(after)
        @engine.append_messages([Samagotchi::ContextNote.message(note_id: "n1", text: "later", source: "continue")])
        expect(@bridge.snapshot.dig(:last_turn_drawing, :drawing)).to include("prompt" => "hi")
      end

      # A join draws the line's rows, then the newest answer: a later turn's
      # (a reminder's, a Continue's) would sit under the prompt's rows
      # without its own, in any TUI, an older one too.
      it "is absent when a turn with no prompt ran after the prompt's (a reminder's, a Continue's)" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")
        @engine.run_turn(@session, nil, continue: true, on_event: ->(_e) {})
        expect(Samagotchi::Bridge::TurnDrawings.read(File.dirname(drawings_path)).size).to eq(2)

        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)
      end

      it "reads the prompt's line from the file in a later worker, a note after it" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")
        prompt_id = @session.messages.reverse_each.find { |m| m[:role] == "user" }[:turn_id]
        @engine.append_messages([Samagotchi::ContextNote.message(note_id: "n1", text: "later", source: "chi_note")])

        @bridge.stop
        @bridge = described_class.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id)
        expect(@bridge.snapshot.dig(:last_turn_drawing, :drawing)).to include("turn_id" => prompt_id)
      end

      it "is absent once the turn's last message is another one, the count unchanged (its digest differs)" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")
        after = @engine.messages_checkpoint
        expect(@bridge.snapshot).to have_key(:last_turn_drawing)

        @engine.rollback_to(after[0...-1] + [after.last.merge(content: "another answer")])
        expect(@session.messages.size).to eq(after.size)
        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)
      end

      it "is absent for a line over what a restart reads back (TurnDrawings::TAIL_BYTES)" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")
        expect(@bridge.snapshot).to have_key(:last_turn_drawing)

        stub_const("Samagotchi::Bridge::TurnDrawings::TAIL_BYTES", 64)
        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)
      end

      it "starts from the file's last line, and skips one it can't read (another version)" do
        start_bridge
        answer_turns
        run_turn_sync(@engine, @session, "hi")
        @bridge.stop
        @bridge = described_class.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id)
        expect(@bridge.snapshot.dig(:last_turn_drawing, :drawing)).to include("prompt" => "hi")

        @bridge.stop
        line = JSON.parse(File.readlines(drawings_path).last).merge("v" => 99)
        File.write(drawings_path, "#{JSON.generate(line)}\n")
        @bridge = described_class.new(engine: @engine, **bridge_parts(@engine), state_dir: state_dir, session_id: @session.id)
        expect(@bridge.snapshot).not_to have_key(:last_turn_drawing)
      end
    end

    it "delivers live events across a turn without a hanging client stalling it" do
      start_bridge
      client = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
      @clients = [client]
      wait_for("the stream to open") { @bridge.open_streams == 1 } # the acceptor + per-connection subscribe happened

      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi")

      events = client.wait_for(2, timeout: 3)
      expect(events.map { |e| e[:data]&.fetch("type", nil) }).to include("turn_started")
    end

    it "delivers identical events to multiple subscribers (many-to-one fan-out)" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi")

      a = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start.wait_for(3, timeout: 3)
      b = (@clients << SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret)).last.start.wait_for(3, timeout: 3)
      expect(a.map { |e| e[:data] }).to eq(b.map { |e| e[:data] })
    end

    it "resumes via ?from_seq= by replaying buffered events then continuing live" do
      start_bridge
      c1 = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi 1")
      # The turn's events reach c1 on the bridge's threads, maybe after
      # run_turn returned (live, or replayed if c1 subscribed late).
      completed = ->(events, after: 0) { events.any? { |e| e[:data]["type"] == "turn_completed" && e[:id].to_i > after } }
      expect(completed.call(c1.wait_until { |events| completed.call(events) })).to be(true)
      last_seen = c1.last[:id]
      c1.stop

      # Turn runs while c1 is gone → buffered in the ring.
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi 2")

      # Reconnect from last_seen: replay the buffered window then go live.
      c2 = SSEClient.new(@bridge_port, @session.id, last_event_id: last_seen, secret: @bridge_secret).start
      @clients << c2
      events = c2.wait_until { |seen| completed.call(seen, after: last_seen.to_i) }
      expect(completed.call(events, after: last_seen.to_i)).to be(true)
      ordered = events.map { |e| e[:id].to_i }
      expect(ordered).not_to be_empty
      expect(ordered).to eq(ordered.uniq.sort)
      # The replayed/live ids are all reachable from the reconnect cursor.
      expect(ordered.first).to be >= last_seen.to_i
    end

    describe "joining with ?snapshot=1" do
      # A kernel that emits +events+, then holds the turn open until released.
      def hold_turn_after(*events, conversation: [])
        release = Queue.new
        allow(backend).to receive(:complete) do |messages:, **kwargs|
          events.each { |e| kwargs[:on_stream_event].call(e) }
          yield if block_given?
          release.pop
          Samagotchi::LLM::ModelResult.new(
            text: "done", conversation: messages + conversation, exhausted: false,
            pending_tool_calls: false, tool_activity: []
          )
        end
        release
      end

      it "gets the whole in-progress turn after more events than the ring holds, then the rest live" do
        start_bridge
        chunks = Array.new(300) { |i| { type: :generation_chunk, iteration: 1, content: "c#{i} " } }
        release = hold_turn_after({ type: :generation_started, iteration: 1 }, *chunks,
                                  conversation: [{ role: "model", content: "done" }])
        turn = Thread.new { run_turn_sync(@engine, @session, "long one") }
        wait_for("the turn's 302 events") { @engine.event_count >= 302 }

        c = SSEClient.new(@bridge_port, @session.id, snapshot: true, secret: @bridge_secret).start
        @clients << c
        first = c.wait_for(1).first
        release << true
        turn.join

        expect(first[:data]["type"]).to eq("snapshot")
        snap = first[:data]["snapshot"]
        expect(first[:id].to_i).to eq(snap["event_seq"])
        expect(snap["current_turn"]["prompt"]).to eq("long one")
        expect(snap["current_turn"]["parts"].map { |p| p["text"] }.join).to eq(chunks.map { |e| e[:content] }.join)
        expect(snap["messages"]).to eq([])

        # The completion events arrive live.
        rest = c.wait_until { |seen| seen.any? { |e| e[:data]["type"] == "turn_completed" } }.drop(1)
        ids = rest.map { |e| e[:id].to_i }
        expect(ids.first).to eq(first[:id].to_i + 1)
        expect(ids).to eq((ids.first..ids.last).to_a)
        expect(rest.map { |e| e[:data]["type"] }).to include("turn_completed")
      end

      it "takes the frame's session state with the event log held, as the snapshot" do
        start_bridge
        held = []
        allow(@engine).to receive(:session_state_snapshot).and_wrap_original do |original, *args|
          # Another thread can't take the event log while this one holds it.
          held << Thread.new { @engine.synchronize_events { true } }.join(0.2).nil?
          original.call(*args)
        end

        c = SSEClient.new(@bridge_port, @session.id, snapshot: true, secret: @bridge_secret).start
        @clients << c
        first = c.wait_for(1).first

        expect(first[:data]["type"]).to eq("snapshot")
        expect(first[:data]["session_state_snapshot"]["event_seq"]).to eq(first[:data]["snapshot"]["event_seq"])
        expect(held).to eq([true])
      end

      it "carries the running turn's last working set, which its messages lag" do
        start_bridge
        set = { type: :working_set_updated, items: [{ kind: "file", key: "/w/a.rb", state: "live" }], at: 3 }
        release = hold_turn_after({ type: :generation_started, iteration: 1 }, set,
                                  conversation: [{ role: "model", content: "done" }])
        expect(@bridge.snapshot[:working_set]).to be_nil
        turn = Thread.new { run_turn_sync(@engine, @session, "mid turn") }
        wait_for("the working set in the snapshot") { @bridge.snapshot[:working_set] }
        expect(@bridge.snapshot).not_to have_key(:idle_working_set)

        body = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("snapshot")
        release << true
        turn.join

        expect(body["snapshot"]["working_set"])
          .to eq("items" => [{ "kind" => "file", "key" => "/w/a.rb", "state" => "live" }], "at" => 3)
        expect(body["snapshot"]["messages"]).to eq([])
        expect(@bridge.snapshot).to include(working_set: nil, current_turn: nil)
      end

      it "includes the idle working set that the engine announces" do
        start_bridge
        @engine.session = @session
        @session.messages << {
          role: "system", kind: "working_set",
          working_set_ops: [{ "op" => "add", "kind" => "file", "key" => "/w/a.rb", "label" => "a.rb" }]
        }
        announced = []
        @engine.subscribe(observer: ->(event) { announced << event if event[:type] == :working_set_updated })

        @engine.announce_working_set
        event = announced.fetch(0)

        expect(@bridge.snapshot[:idle_working_set]).to eq(event.slice(:items, :at, :adds))
      end

      it "omits the idle working set when it cannot be built" do
        start_bridge
        allow(@engine).to receive(:working_set_snapshot).and_raise(RuntimeError, "broken working set")

        expect(@bridge.snapshot).not_to have_key(:idle_working_set)
      end

      it "includes the live objectives view from the running conversation" do
        start_bridge
        running = [{ role: "model", content: "in progress" }]
        view = { items: [{ id: "O1", text: "live", status: "active" }] }
        allow(@engine).to receive(:live_conversation).and_return(running)
        expect(Samagotchi::Objectives).to receive(:view).with(
          @session.id, @session.messages, state_dir: state_dir, running: running
        ).and_return(view)

        expect(@bridge.snapshot).to include(objectives: view)
      end

      it "omits objectives when the view cannot be read" do
        start_bridge
        allow(Samagotchi::Objectives).to receive(:view).and_raise(RuntimeError, "broken objectives")

        snapshot = @bridge.snapshot

        expect(snapshot).to include(:messages, :event_seq)
        expect(snapshot).not_to have_key(:objectives)
      end

      it "includes nil objectives when the worker has no list" do
        start_bridge
        allow(Samagotchi::Objectives).to receive(:view).and_return(nil)

        expect(@bridge.snapshot).to include(objectives: nil)
      end

      it "serves the same snapshot over GET /session/:id/snapshot, with the session state at its seq" do
        start_bridge
        release = hold_turn_after({ type: :generation_chunk, iteration: 1, content: "half " },
                                  conversation: [{ role: "model", content: "done" }])
        turn = Thread.new { run_turn_sync(@engine, @session, "mid turn") }
        wait_for("the turn's first part in the snapshot") { @bridge.snapshot.dig(:current_turn, :parts)&.any? }

        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
        body = client.get_json("snapshot")
        missing = Samagotchi::BridgeClient.new(session_id: "nope", port: @bridge_port, secret: @bridge_secret).get_json("snapshot")
        release << true
        turn.join

        snap = body["snapshot"]
        expect(snap["current_turn"]["prompt"]).to eq("mid turn")
        expect(snap["current_turn"]["parts"].map { |p| p["text"] }).to eq(["half "])
        expect(snap["messages"]).to eq([])
        expect(snap["queued"]).to eq([])
        expect(snap).to have_key("recap")
        expect(snap).to have_key("saved_recap")
        expect(snap).to have_key("continue_offer")
        expect(snap).to have_key("pending_question")
        expect(body["session_state_snapshot"]).to include("status" => "running", "event_seq" => snap["event_seq"])
        expect(snap["event_id"]).to eq("#{snap["event_seq"]}-#{@bridge.epoch}")
        expect(body["session_state_snapshot"]["event_id"]).to eq(snap["event_id"])
        expect(missing).to be_nil
      end

      it "says the running generation's phase in current_turn.generation (SteerCut#generation_snapshot), none after it" do
        start_bridge
        release = hold_turn_after({ type: :generation_started, iteration: 1 },
                                  { type: :generation_chunk, iteration: 1, thinking: "hm", content: "" },
                                  conversation: [{ role: "model", content: "done" }])
        turn = Thread.new { run_turn_sync(@engine, @session, "thinking one") }
        wait_for("the generation's thinking-only phase in the snapshot") do
          @bridge.snapshot.dig(:current_turn, :generation, :thinking_only)
        end

        live = @bridge.snapshot[:current_turn][:generation]
        release << true
        turn.join

        expect(live).to include(thinking_only: true)
        expect(live[:age]).to be_a(Float)
        expect(@engine.generation_snapshot).to be_nil
      end

      describe "GET /session/:id/tail" do
        def tail(session_id = @session.id)
          Samagotchi::BridgeClient.new(session_id: session_id, port: @bridge_port, secret: @bridge_secret).get_json("tail")
        end

        it "carries the session state, the last answer and the cards at one event_seq, no message list" do
          start_bridge
          @engine.session = @session
          @session.messages = [
            { role: "user", content: "check", turn_id: "t1" },
            { role: "assistant", content: "", tool_calls: [{ id: "c1" }] },
            { role: "tool_response", content: "out" },
            { role: "assistant", content: "All **good**." }
          ]
          @engine.show_card(source: "spec", title: "Card", body: "body", id: "card-1")

          body = tail
          state = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("state")

          expect(body.keys).to contain_exactly("session_id", "working_directory", "session_state_snapshot", "answer", "cards", "event_seq", "event_id", "refs")
          expect(body["working_directory"]).to eq(@session.working_directory)
          expect(body["answer"]).to eq("role" => "assistant", "content" => "All **good**.")
          expect(body["cards"].map { |c| c["id"] }).to eq(["card-1"])
          expect(body["event_seq"]).to eq(state["session_state_snapshot"]["event_seq"])
          expect(body["session_state_snapshot"]).to include("event_seq" => body["event_seq"], "event_id" => body["event_id"])
          expect(body["event_id"]).to eq("#{body["event_seq"]}-#{@bridge.epoch}")
        end

        # messages-edit P4b/P4c: the refs of the turn's opening and answer, which the page stamps on its live
        # bubbles, in any session (P4c: before its first edit too, for the pill).
        it "names the turn's opening and answer by their refs, before an edit and after one" do
          start_bridge
          @engine.session = @session
          @session.messages = [
            { role: "user", content: "check", turn_id: "t1" },
            { role: "assistant", content: "Old." },
            { role: "user", content: "again", turn_id: "t2" },
            { role: "assistant", content: "New." }
          ]
          expect(tail["refs"]).to eq("opening" => Samagotchi::LLMContextRefs.entry_ref(@session.messages, 2),
                                     "answer" => Samagotchi::LLMContextRefs.entry_ref(@session.messages, 3))

          Samagotchi::LLMContextEdit.store(@session.messages[1], Samagotchi::LLMContextEdit.new(
            id: Samagotchi::LLMContextEdit::SELF, kind: :drop, note: "n", by: "user",
            staged_at: "2026-12-15T10:00:00Z", applied_at: "2026-12-15T10:00:00Z"
          ))
          refs = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("tail?turn_id=t2")["refs"]
          expect(refs).to eq("opening" => Samagotchi::LLMContextRefs.entry_ref(@session.messages, 2),
                             "answer" => Samagotchi::LLMContextRefs.entry_ref(@session.messages, 3))
        end

        it "has a null answer on a fresh session, and 404s another session's id" do
          start_bridge
          @engine.session = @session

          expect(tail["answer"]).to be_nil
          expect(tail("nope")).to be_nil
        end

        it "?turn_id= answers that turn's answer; an unknown or empty id the newest" do
          start_bridge
          @engine.session = @session
          @session.messages = [
            { role: "user", content: "first", turn_id: "tA" },
            { role: "assistant", content: "answer A" },
            { role: "user", content: "late line", kind: Samagotchi::Speaker::INPUT_KIND },
            { role: "user", content: "second", turn_id: "tB" },
            { role: "assistant", content: "answer B" }
          ]

          expect(tail.dig("answer", "content")).to eq("answer B")
          expect(Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
            .get_json("tail?turn_id=tA").dig("answer", "content")).to eq("answer A")
          expect(Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
            .get_json("tail?turn_id=tB").dig("answer", "content")).to eq("answer B")
          %w[nope =].each do |id|
            expect(Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
              .get_json("tail?turn_id=#{id}").dig("answer", "content")).to eq("answer B")
          end
          # The query reaches no other route: /state answers as ever.
          expect(Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
            .get_json("state?turn_id=tA")).to include("session_state_snapshot")
        end

        it "takes the event log once and never copies the conversation" do
          start_bridge
          @engine.session = @session
          @session.messages = [{ role: "user", content: "q" }, { role: "assistant", content: "a" }]
          held = []
          allow(@engine).to receive(:session_state_snapshot).and_wrap_original do |original, *args|
            held << Thread.new { @engine.synchronize_events { true } }.join(0.2).nil?
            original.call(*args)
          end
          expect(@engine).not_to receive(:messages_checkpoint)

          expect(tail["answer"]).to eq("role" => "assistant", "content" => "a")
          expect(held).to eq([true])
        end
      end

      describe "GET /session/:id/working_set/item" do
        def item_get(query)
          Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get("working_set/item?#{query}")
        end

        it "answers the item's timeline from the engine, with at and running; a key with spaces and & arrives intact" do
          start_bridge
          @engine.session = @session
          key = File.join(@session.working_directory, "my dir/a&b.rb")
          @session.messages = [
            { role: "user", content: "go" },
            { role: "model", content: "", tool_calls: [{ id: "c1", name: "read", arguments: { "path" => key } }] },
            { role: "tool_response", content: "[read]\none\n", tool_call_id: "c1", tool_ids: ["t1"] }
          ]

          status, body = item_get(URI.encode_www_form(kind: "file", key: key))

          expect(status).to eq(200)
          expect(body).to include("kind" => "file", "key" => key, "at" => 3, "running" => false)
          expect(body["events"].map { |e| [e["tool_id"], e["op"], e["text"]] }).to eq([%W[t1 read one\n]])
          expect(Samagotchi::Bridge::FEATURES).to include("working_set_item")
        end

        it "passes now=1 and latest=1 on and refuses a kind it doesn't know or a blank key with 400, in chi web's words" do
          start_bridge
          @engine.session = @session
          allow(@engine).to receive(:working_set_item).and_call_original

          expect(item_get("kind=memory&key=notes&now=1").first).to eq(200)
          expect(@engine).to have_received(:working_set_item).with(kind: "memory", key: "notes", now: true, latest: false)
          expect(item_get("kind=file&key=x&latest=1")).to eq([200, { "kind" => "file", "key" => "x", "events" => [],
                                                                     "counts" => { "read" => 0, "edit" => 0 }, "latest" => true,
                                                                     "at" => 0, "running" => false }])
          refused = [400, { "error" => "invalid_item", "detail" => Samagotchi::WorkingSet::INVALID_ITEM }]
          expect(item_get("kind=dir&key=x")).to eq(refused)
          expect(item_get("kind=file&key=%20")).to eq(refused)
          expect(item_get("kind=file")).to eq(refused)
          # A query URI can't decode (a raw invalid byte) is refused the same way, not a 500.
          expect(@bridge.send(:handle_working_set_item, @session.id, nil, "kind=file&key=\xFF").drop(1))
            .to eq([400, { error: "invalid_item", detail: Samagotchi::WorkingSet::INVALID_ITEM }])
        end
      end

      it "carries the guardrail load warning once the first turn announced it" do
        start_bridge
        @engine.guardrail_failures.add("hook g.rb (config)", "LoadError: x", required: false)
        expect(@bridge.snapshot[:guardrail_warning]).to be_nil

        stub_backend_emit
        run_turn_sync(@engine, @session, "hi")

        expect(@bridge.snapshot[:guardrail_warning]).to eq("hook g.rb (config) failed to load (LoadError: x)")
      end

      it "carries the guardrail load warning announced before any turn (a worker's, once its Bridge is up)" do
        start_bridge
        @engine.guardrail_failures.add("hook g.rb (config)", "LoadError: x", required: false)
        @engine.announce_load_events!

        expect(@bridge.snapshot[:guardrail_warning]).to eq("hook g.rb (config) failed to load (LoadError: x)")
      end

      it "carries the plugins' init tasks while they run" do
        start_bridge
        gate = Queue.new
        @engine.add_init_task(bundle: "b", label: "Warming up", plugin_label: "x", provides_tools: false, quiet: false,
                              timeout: 5) { gate.pop }
        expect(@bridge.snapshot[:init_tasks]).to eq([])
        @engine.start_init_tasks!
        wait_for("the init task in the snapshot") { @bridge.snapshot[:init_tasks].any? }
        expect(@bridge.snapshot[:init_tasks]).to eq([{ bundle: "b", id: "b-1", label: "Warming up" }])
        gate << :go
        wait_for("the init task to leave the snapshot") { @bridge.snapshot[:init_tasks].empty? }
      end

      it "is followed by BridgeClient#follow: snapshot first, then gap-free live events" do
        start_bridge
        release = hold_turn_after({ type: :generation_chunk, iteration: 1, content: "half " },
                                  conversation: [{ role: "model", content: "done" }])
        turn = Thread.new { run_turn_sync(@engine, @session, "mid turn") }
        wait_for("the turn's first part in the snapshot") { @bridge.snapshot.dig(:current_turn, :parts)&.any? }

        events = Queue.new
        stream = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).follow { |e| events << e }
        snap = pop!(events, "the snapshot")
        release << true
        turn.join
        live = []
        live << pop!(events, "the live events") until live.last&.dig("type") == "turn_completed"
        stream.close

        expect(snap["type"]).to eq("snapshot")
        expect(snap.dig("snapshot", "current_turn", "prompt")).to eq("mid turn")
        seqs = live.map { |e| e["event_seq"] }
        expect(seqs.first).to eq(snap.dig("snapshot", "event_seq") + 1)
        expect(seqs).to eq((seqs.first..seqs.last).to_a)
        expect(stream.last_event_id).to eq("#{seqs.last}-#{@bridge.epoch}")
        expect(stream).not_to be_alive
      end

      it "shows a question that is waiting for an answer" do
        start_bridge
        release = hold_turn_after do
          @engine.request_question(question: "Which?", options: %w[A B])
        end
        turn = Thread.new { run_turn_sync(@engine, @session, "ask me") }
        # Not @engine.pending_question: it is set before :question_requested
        # is emitted, and the snapshot follows the event log.
        wait_for("the pending question in the snapshot") { @bridge.snapshot.dig(:current_turn, :pending_question) }

        c = SSEClient.new(@bridge_port, @session.id, snapshot: true, secret: @bridge_secret).start
        @clients << c
        snap = c.wait_for(1).first[:data]["snapshot"]
        @engine.answer_question(id: @engine.pending_question.id, selected: ["A"])
        release << true
        turn.join

        expect(snap["current_turn"]["pending_question"]).to include("question" => "Which?", "options" => %w[A B])
      end

      it "never shows a turn both in messages and as the current turn" do
        start_bridge
        turns = 30
        allow(backend).to receive(:complete) do |messages:, **kwargs|
          prompt = messages.last[:content]
          kwargs[:on_stream_event].call(type: :generation_chunk, iteration: 1, content: "x")
          Samagotchi::LLM::ModelResult.new(
            text: "r-#{prompt}", conversation: messages + [{ role: "model", content: "r-#{prompt}" }],
            exhausted: false, pending_tool_calls: false, tool_activity: []
          )
        end
        snapshots = []
        done = false
        # Thread.pass: Ruby mutexes are not fair, and a tight loop would starve the turn.
        reader = Thread.new { (snapshots << @bridge.snapshot; Thread.pass) until done }
        turns.times { |i| run_turn_sync(@engine, @session, "p#{i}") }
        done = true
        reader.join

        expect(snapshots.size).to be > turns
        snapshots.each do |snap|
          replies = snap[:messages].select { |m| m[:role] == "model" }.map { |m| m[:content] }
          if (turn = snap[:current_turn])
            expect(replies).not_to include("r-#{turn[:prompt]}")
          end
          expect(replies.size).to eq(snap[:messages].count { |m| m[:role] == "user" }) unless snap[:current_turn]
        end
        expect(snapshots.map { |s| s[:event_seq] }).to eq(snapshots.map { |s| s[:event_seq] }.sort)
      end
    end

    it "numbers a reset frame with its snapshot's own event_seq" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi")

      c = SSEClient.new(@bridge_port, @session.id, last_event_id: "100000", secret: @bridge_secret).start
      @clients << c
      reset = c.wait_for(1).first
      expect(reset[:data]["type"]).to eq("reset")
      expect(reset[:id].to_i).to eq(reset[:data]["snapshot"]["event_seq"])
      expect(reset[:data]["session_state_snapshot"]["event_seq"]).to eq(reset[:id].to_i)
      expect(reset[:data]["snapshot"]).to include("messages" => [], "current_turn" => nil)
      expect(reset[:id]).to eq("#{reset[:id].to_i}-#{@bridge.epoch}")
      expect(reset[:data]["snapshot"]["event_id"]).to eq(reset[:id])
      expect(reset[:data]["session_state_snapshot"]["event_id"]).to eq(reset[:id])

      # The cursor was ahead of this worker (it restarted): later events must
      # still arrive, not be dropped as already seen.
      run_turn_sync(@engine, @session, "after the reset")
      after = c.wait_for(3).drop(1)
      expect(after.first[:data]).to include("type" => "turn_started", "prompt" => "after the reset")
      expect(after.first[:id].to_i).to eq(reset[:id].to_i + 1)
    end

    # The next worker's event_seq starts over. A cursor from the worker before
    # it must not be taken as a position in the new one (it skipped events).
    it "resets a cursor from an earlier worker instead of replaying from its seq" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "on the first worker")
      first = SSEClient.new(@bridge_port, @session.id, secret: @bridge_secret).start
      @clients << first
      old_cursor = first.wait_for(3).last[:id]
      old_epoch = @bridge.epoch
      @bridge.stop

      # The next worker: a new Engine and Bridge, with more events than the
      # old cursor's seq.
      start_bridge
      stub_backend_emit(*Array.new(5) { { type: :generation_chunk, iteration: 1, content: "x" } })
      run_turn_sync(@engine, @session, "on the next worker")
      expect(@engine.event_count).to be > old_cursor.to_i
      expect(@bridge.epoch).not_to eq(old_epoch)

      c = SSEClient.new(@bridge_port, @session.id, last_event_id: old_cursor, secret: @bridge_secret).start
      @clients << c
      reset = c.wait_for(1).first
      expect(reset[:data]["type"]).to eq("reset")
      expect(reset[:id]).to eq("#{@engine.event_count}-#{@bridge.epoch}")
    end

    it "emits a reset marker (not a stall) when reconnecting past the served window" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi")

      c = SSEClient.new(@bridge_port, @session.id, last_event_id: "100000", secret: @bridge_secret).start
      @clients << c
      events = c.wait_for(1, timeout: 3)
      reset = events.find { |e| e[:data]&.fetch("type") == "reset" }
      expect(reset).not_to be_nil
      expect(reset[:data]["session_state_snapshot"]).to have_key("event_seq")
    end

    it "holds the stream open without a reset marker when the client is fully caught up" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 },
                        { type: :generation_completed, iteration: 1, content: "hi" })
      run_turn_sync(@engine, @session, "hi")

      _, state = get_state
      current_seq = state.dig("session_state_snapshot", "event_seq").to_i
      expect(current_seq).to be > 0

      c = SSEClient.new(@bridge_port, @session.id, last_event_id: current_seq.to_s, secret: @bridge_secret).start
      @clients << c
      wait_for("the stream to open") { @bridge.open_streams == 1 }
      # A reset would come in the replay, before any live event: the next
      # turn's events arriving show the replay is over.
      run_turn_sync(@engine, @session, "hi again")
      events = c.wait_until { |seen| seen.any? { |e| e[:data]&.fetch("type") == "turn_started" } }
      expect(events.map { |e| e[:data]&.fetch("type") }).to include("turn_started")
      reset = events.find { |e| e[:data]&.fetch("type") == "reset" }
      expect(reset).to be_nil
      # The connection stays serviceable: status is 200 and no reset was sent.
      expect(c.status_code).to eq(200)
    end

    it "returns a 2xx ACK (enqueued_id + accepted) for a valid POST" do
      start_bridge
      body = JSON.generate(session_id: @session.id, prompt: "hello there")
      status, resp = post_turn(body)
      expect(status).to be_between(200, 299)
      expect(resp["status"]).to eq("accepted")
      expect(resp).to have_key("enqueued_id")
    end

    describe "a turn's delivery" do
      def input_dir
        File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      end

      def queued_inputs
        Dir.glob(File.join(input_dir, "*.json")).sort.map { |f| JSON.parse(File.read(f)) }
      end

      it "refuses a delivery that is not a string, before anything is queued" do
        start_bridge
        status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "hi", delivery: 5))

        expect(status).to eq(400)
        expect(resp).to include("error" => "bad_delivery")
        expect(queued_inputs).to be_empty
      end

      describe "queue" do
        def running_turn!
          @bridge.instance_variable_get(:@accumulator).call(type: :turn_started, prompt: "long one")
        end

        def snapshot
          Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("snapshot")["snapshot"]
        end

        it "writes it into the file and acks queue while a turn runs; turn_enqueued and the snapshot's queued say so" do
          start_bridge
          running_turn!
          announced = []
          @engine.subscribe(observer: ->(event) { announced << event if event[:type] == :turn_enqueued })
          allow(@engine.steer_cut).to receive(:cut_for_steer)

          status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "later", delivery: "queue"))

          expect(status).to eq(202)
          expect(resp).to include("delivery" => "queue")
          expect(resp).not_to have_key("cut")
          expect(@engine.steer_cut).not_to have_received(:cut_for_steer)
          expect(queued_inputs.map { |q| q["delivery"] }).to eq(["queue"])
          expect(announced.last).to include(delivery: "queue", prompt: "later")
          expect(snapshot["queued"]).to contain_exactly(include("prompt" => "later", "delivery" => "queue"))
        end

        it "is what a Verify or Revise turn gets whatever it asked: never a cut, and queue while a turn runs" do
          start_bridge
          running_turn!
          announced = []
          @engine.subscribe(observer: ->(event) { announced << event if event[:type] == :turn_enqueued })
          allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now)
          revises = { turn_id: "123e4567-e89b-12d3-a456-426614174000" }

          _, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "shorter", delivery: "cut", revises: revises))

          expect(resp).to include("delivery" => "queue")
          expect(resp).not_to have_key("cut")
          expect(@engine.steer_cut).not_to have_received(:cut_for_steer)
          expect(announced.last).to include(delivery: "queue", prompt: "shorter")
        end

        it "acks next_step to an idle worker (the file runs as the next turn), with no delivery on turn_enqueued" do
          start_bridge
          announced = []
          @engine.subscribe(observer: ->(event) { announced << event if event[:type] == :turn_enqueued })

          status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "now then", delivery: "queue"))

          expect(status).to eq(202)
          expect(resp).to include("delivery" => "next_step")
          expect(queued_inputs.map { |q| q["delivery"] }).to eq(["queue"])
          expect(announced.last).not_to have_key(:delivery)
        end
      end

      it "takes a missing or unknown delivery as the default, without writing the key" do
        start_bridge
        post_turn(JSON.generate(session_id: @session.id, prompt: "hello"))
        post_turn(JSON.generate(session_id: @session.id, prompt: "hello", delivery: "now"))

        expect(queued_inputs.map { |q| q["delivery"] }).to eq([nil, nil])
      end

      it "accepts cut, which the file does not carry (the Bridge cuts itself)" do
        start_bridge
        allow(@engine.steer_cut).to receive(:cut_for_steer).and_return(:now)
        expect(post_turn(JSON.generate(session_id: @session.id, prompt: "cut it", delivery: "cut")).first)
          .to be_between(200, 299)

        expect(queued_inputs.map { |q| q["delivery"] }).to eq([nil])
        expect(@engine.steer_cut).to have_received(:cut_for_steer)
      end
    end

    describe "a turn's deadline" do
      def input_dir
        File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      end

      # A request that waited in the socket while the worker was frozen: its
      # client has timed out and said it was not sent.
      it "drops a turn whose deadline has passed: nothing queued, announced or woken, and a warning logged" do
        wakes = []
        start_bridge(on_input: -> { wakes << true })
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })
        allow(Samagotchi::Log).to receive(:warn).and_call_original

        status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "stale", client_id: "cli:send",
                                               deadline: Time.now.to_f - 5))

        expect(status).to eq(408)
        expect(resp).to include("error" => "deadline_passed")
        expect(Dir.exist?(input_dir) ? Dir.children(input_dir) : []).to be_empty
        expect(seen).to be_empty
        expect(wakes).to be_empty
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:bridge, "turn_expired", hash_including(sid: @session.id, client_id: "cli:send", late: be > 4))
      end

      it "accepts a turn before its deadline" do
        start_bridge

        status, = post_turn(JSON.generate(session_id: @session.id, prompt: "fresh", deadline: Time.now.to_f + 25))

        expect(status).to eq(202)
        expect(Dir.children(input_dir).size).to eq(1)
      end

      it "accepts a turn with no deadline, as an older client sends it" do
        start_bridge

        status, = post_turn(JSON.generate(session_id: @session.id, prompt: "old client"))

        expect(status).to eq(202)
        expect(Dir.children(input_dir).size).to eq(1)
      end

      # The real client against a worker that reads the request only after
      # the client gave up (its event log held past the read timeout, as a
      # frozen worker would): the client reports a timeout, the turn never runs.
      it "never runs a turn its BridgeClient timed out on" do
        start_bridge(input_format: 2)
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })
        dropped = Queue.new
        allow(Samagotchi::Log).to receive(:warn).and_wrap_original do |original, *args, **kw|
          dropped << args[1] if args[1] == "turn_expired"
          original.call(*args, **kw)
        end
        held = Queue.new
        release = Queue.new
        # The event log held until the client gave up (past its read timeout).
        holder = Thread.new { @engine.synchronize_events { held << true; release.pop } }
        held.pop
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret, read_timeout: 0.5)

        expect { client.post_turn(prompt: "late", client_id: "cli:send") }.to raise_error(Errno::ETIMEDOUT)
        release << true
        holder.join

        expect(pop!(dropped, "the dropped turn")).to eq("turn_expired")
        expect(Dir.exist?(input_dir) ? Dir.children(input_dir) : []).to be_empty
        expect(seen).to be_empty
      ensure
        release&.push(true)
        holder&.join
      end

      it "answers 400 for a deadline that is not a number" do
        start_bridge

        status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "hi", deadline: "soon"))

        expect(status).to eq(400)
        expect(resp["error"]).to eq("bad_deadline")
      end
    end

    it "announces :turn_enqueued with the client's id and the ACK's enqueued_id" do
      start_bridge
      seen = []
      @engine.subscribe(observer: ->(e) { seen << e })

      status, resp = post_turn(JSON.generate(session_id: @session.id, prompt: "hello there", client_id: "web:tab-1"))

      expect(status).to eq(202)
      expect(seen.map { |e| e.except(:event_seq) }).to eq([
        { type: :turn_enqueued, enqueued_id: resp["enqueued_id"], client_id: "web:tab-1", prompt: "hello there" }
      ])
      input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
      expect(Dir.children(input_dir).size).to eq(1)
    end

    it "refuses a turn for another session, by path or body, and writes nothing" do
      start_bridge
      other = make_session

      status, resp = post_turn(JSON.generate(session_id: other.id, prompt: "for someone else"))
      expect([status, resp["error"]]).to eq([404, "unknown_session"])

      uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{other.id}/turn")
      res = Net::HTTP.post(uri, JSON.generate(session_id: other.id, prompt: "for someone else"),
                           "Content-Type" => "application/json", **secret_header)
      expect([res.code.to_i, JSON.parse(res.body)["error"]]).to eq([404, "unknown_session"])

      expect(Dir.glob(File.join(state_dir, "*", "input", "*"))).to be_empty
    end

    it "announces nothing for a turn it fails to write" do
      start_bridge
      seen = []
      @engine.subscribe(observer: ->(e) { seen << e })

      allow(Samagotchi::SessionInbox).to receive(:write_input).and_return(false)
      status, = post_turn(JSON.generate(session_id: @session.id, prompt: "lost"))
      expect(status).to eq(500)

      expect(seen).to be_empty
    end

    it "wakes its worker after it queues a turn for its own session, and only then" do
      wakes = []
      start_bridge(on_input: -> { wakes << Dir.glob(File.join(state_dir, "*", "input", "*")).size })

      post_turn(JSON.generate(session_id: @session.id, prompt: "mine"))
      # Woken after the write: the worker then finds the file.
      expect(wakes).to eq([1])

      allow(Samagotchi::SessionInbox).to receive(:write_input).and_return(false)
      status, = post_turn(JSON.generate(session_id: @session.id, prompt: "lost"))

      expect(status).to eq(500)
      expect(wakes).to eq([1])
    end

    it "returns 400 for a malformed POST and creates no turn" do
      start_bridge
      status, = post_turn("")
      expect(status).to eq(400)

      status2, = post_turn(JSON.generate(prompt: "missing session id"))
      expect(status2).to eq(400)
    end

    it "returns the snapshot via GET /session/:id/state" do
      start_bridge
      stub_backend_emit({ type: :generation_started, iteration: 1 })
      run_turn_sync(@engine, @session, "hi")
      status, resp = get_state

      expect(status).to eq(200)
      expect(resp["session_state_snapshot"]).to include("status", "message_count", "event_seq")
      state = resp["session_state_snapshot"]
      expect(state["event_id"]).to eq("#{state["event_seq"]}-#{@bridge.epoch}")
    end

    it "reads GET /session/:id/state with the event log held, so event_id matches the state" do
      start_bridge
      held = []
      allow(@engine).to receive(:session_state_snapshot).and_wrap_original do |original, *args|
        # Another thread can't take the event log while this one holds it.
        held << Thread.new { @engine.synchronize_events { true } }.join(0.2).nil?
        original.call(*args)
      end

      status, resp = get_state

      expect([status, held]).to eq([200, [true]])
      state = resp["session_state_snapshot"]
      expect(state["event_id"]).to eq("#{state["event_seq"]}-#{@bridge.epoch}")
    end

    it "answers /stats with the Engine's stats snapshot" do
      start_bridge
      allow(@engine).to receive(:stats_snapshot).and_return({ turns: 0, context_window_tokens: 4096 })

      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/stats"), secret_header)

      expect([res.code, JSON.parse(res.body)["metrics"]]).to eq(["200", { "turns" => 0, "context_window_tokens" => 4096 }])
    end

    it "keeps only the live connections' threads: an ended one's goes when the next connection comes" do
      start_bridge
      allow(@engine).to receive(:stats_snapshot).and_return({ turns: 0 })
      uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/stats")
      threads = -> { @bridge.instance_variable_get(:@connection_threads) }

      5.times { Net::HTTP.get_response(uri, secret_header) }
      wait_for("the connections to end") { threads.call.none?(&:alive?) }
      Net::HTTP.get_response(uri, secret_header)

      expect(threads.call.size).to eq(1)
    end

    it "logs each answered request at debug level (method, path, status, time), never its body" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log, level: :debug)
      start_bridge
      allow(@engine).to receive(:stats_snapshot).and_return({ turns: 0 })

      Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/stats"), secret_header)

      record = wait_for("the request's log record") do
        File.exist?(log) && File.open(log) { |io| Samagotchi::LogLine.each_record(io).find { |r| r.tag == "bridge" && r.event == "request" } }
      end
      expect(record.fields.except("ms")).to eq("method" => "GET", "path" => "/session/#{@session.id}/stats", "status" => "200")
    end

    it "closes the connection after a refusal, so a keep-alive stream request reads it to its end at once" do
      start_bridge
      sock = TCPSocket.new("127.0.0.1", @bridge_port)
      sock.write("GET /session/#{@session.id}/stream HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: keep-alive\r\n\r\n")
      raw = wait_until(timeout: 3) { sock.read } # nil only if the Bridge kept it open
      sock.close

      expect(raw).to start_with("HTTP/1.1 403")
      expect(raw).to end_with(JSON.generate(error: "bridge_secret", detail: Samagotchi::BridgeSecret.refused(@session.id)))
    end

    it "ends a stream that names no secret with reason bridge_secret, not after the header timeout" do
      start_bridge
      events = Queue.new
      started = SpecWaiting.mono
      stream = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: nil)
                                       .follow(reconnect_delays: [5]) { |event| events << event }

      expect(pop!(events, "the stream's end")).to eq("type" => "stream_closed", "reason" => "bridge_secret")
      expect(SpecWaiting.mono - started).to be < Samagotchi::BridgeClient::EventStream::HEADER_TIMEOUT # not the full wait
    ensure
      stream&.close
    end

    it "never logs its secret: not at debug level, not for a refused request, not when a handler fails" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log, level: :debug)
      start_bridge
      allow(@engine).to receive(:stats_snapshot).and_raise(RuntimeError, "boom")
      wrong = @bridge_secret.reverse

      Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/stats"), secret_header)
      Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/state"), "X-Chi-Bridge" => wrong)
      post_turn(JSON.generate(session_id: @session.id, prompt: "hi"))
      @bridge.stop

      text = wait_for("the refusal's log line") { File.exist?(log) && File.read(log).then { |t| t if t.include?("secret_refused") } }
      expect(text).to include("handler_failed")
      expect(text).not_to include(@bridge_secret)
      expect(text).not_to include(wrong)
    end

    it "logs nothing when stopped (the closed server ends the accept loop)" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log)
      start_bridge
      @bridge.stop
      join!(@bridge.instance_variable_get(:@accept_thread), "the accept loop") # #stop joined it (2 s at most)

      expect(File.exist?(log) ? File.read(log) : "").not_to include("accept_loop_failed")
    end

    it "backs off after an accept failure, retries, and logs recovery" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log, level: :debug)
      stub_const("#{described_class}::AcceptLoop::ACCEPT_BACKOFF_SECONDS", 0.01)
      start_bridge
      server = @bridge.instance_variable_get(:@server)
      accepts = 0
      allow(server).to receive(:accept).and_wrap_original do |original|
        accepts += 1
        raise Errno::EMFILE, "too many files" if accepts == 1

        original.call
      end
      client = TCPSocket.new("127.0.0.1", @bridge_port)

      wait_for("the connection accepted after EMFILE") do
        accepts >= 2 && @bridge.instance_variable_get(:@connection_threads).any?(&:alive?)
      end
      @bridge.stop

      records = File.open(log) do |io|
        Samagotchi::LogLine.each_record(io).select { |record| record.event.start_with?("accept_loop_failed") }
      end
      expect(records.map { |record| [record.event, record.level] }).to eq([
        %w[accept_loop_failed ERROR], %w[accept_loop_failed_recovered INFO]
      ])
      expect(records.last.fields).to include("failures" => "1")
    ensure
      client&.close
    end

    it "backs off on repeated EMFILE errors and stop wakes the back-off wait" do
      stub_const("#{described_class}::AcceptLoop::ACCEPT_BACKOFF_SECONDS", 0.1)
      start_bridge
      server = @bridge.instance_variable_get(:@server)
      wake_reader = @bridge.instance_variable_get(:@wake_reader)
      accepts = Queue.new
      backoffs = Queue.new
      accept_count = 0
      allow(server).to receive(:accept) do
        accept_count += 1
        accepts << true
        raise Errno::EMFILE, "too many files"
      end
      allow(IO).to receive(:select).and_wrap_original do |original, *args|
        backoffs << args[3] if args.first == [wake_reader]
        original.call(*args)
      end
      client = TCPSocket.new("127.0.0.1", @bridge_port)

      pop!(accepts, "the failed accept")
      expect(pop!(backoffs, "the accept back-off")).to eq(0.1)
      @bridge.stop

      expect(accept_count).to eq(1)
      expect(@bridge.instance_variable_get(:@accept_thread)).not_to be_alive
    ensure
      client&.close
    end

    it "logs a select-time EBADF and ends the accept loop" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log)
      allow(IO).to receive(:select).and_raise(Errno::EBADF, "closed stream")
      start_bridge
      thread = @bridge.instance_variable_get(:@accept_thread)
      join!(thread, "the EBADF accept loop")

      record = File.open(log) { |io| Samagotchi::LogLine.each_record(io).find { |entry| entry.event == "accept_loop_failed" } }
      expect(record.to_h).to include(level: "ERROR", tag: "bridge")
      expect(record.fields).to include("error" => "Errno::EBADF")
    end

    it "closes an accepted client when its connection thread cannot start" do
      start_bridge
      accept_thread = @bridge.instance_variable_get(:@accept_thread)
      server = @bridge.instance_variable_get(:@server)
      accepted = Queue.new
      allow(server).to receive(:accept).and_wrap_original do |original|
        original.call.tap { |io| accepted << io }
      end
      allow(Thread).to receive(:new).and_wrap_original do |original, *args, &block|
        raise ThreadError, "too many threads" if Thread.current == accept_thread

        original.call(*args, &block)
      end
      client = TCPSocket.new("127.0.0.1", @bridge_port)
      accepted_client = pop!(accepted, "the accepted client")

      wait_for("the failed client's socket to close") { accepted_client.closed? }
      expect(accept_thread).to be_alive
    ensure
      @bridge&.stop
      client&.close
    end

    it "answers a request that fails in its handler with 500 and logs it, with the backtrace" do
      log = File.join(Dir.mktmpdir, "chi.log")
      Samagotchi::Log.configure(path: log)
      start_bridge
      allow(@bridge).to receive(:handle_stats).and_raise(RuntimeError, "boom")

      response = Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/stats"), secret_header)
      expect([response.code, JSON.parse(response.body)]).to eq(["500", { "error" => "bridge_error", "detail" => "boom" }])

      wait_for("the log file") { File.exist?(log) }
      record = File.open(log) { |io| Samagotchi::LogLine.each_record(io).find { |r| r.event == "handler_failed" } }
      expect(record.to_h).to include(level: "ERROR", tag: "bridge")
      expect(record.fields).to include("error" => "RuntimeError", "msg" => "boom")
      expect(record.payload).to match(/in [`'](Samagotchi::Bridge#)?dispatch'/) # 3.3: `dispatch', 3.4+ adds the class
    end

    it "rejects an unknown session on the read surface with 404" do
      start_bridge
      _status, resp = get_state_for("does-not-exist")
      expect(resp["error"]).to eq("unknown_session")
    end

    describe "requests from a browser" do
      # Only chi's Ruby clients talk to the Bridge: they send no Origin and
      # no Sec-Fetch-Site. A page in the browser (another website, or a
      # DNS-rebound one) always sends one of them.
      def raw(method, path, headers = {}, body = nil)
        uri = URI("http://127.0.0.1:#{@bridge_port}#{path}")
        req = Net::HTTP.const_get(method.capitalize).new(uri)
        secret_header.merge(headers).each { |k, v| req[k] = v }
        req.body = body if body
        res = Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 2) { |h| h.request(req) }
        [res.code.to_i, res.to_hash, res.body]
      end

      it "refuses a text/plain turn POST carrying an Origin, before the engine sees it" do
        wakes = []
        start_bridge(on_input: -> { wakes << true })
        status, _, body = raw("post", "/session/#{@session.id}/turn",
                              { "Content-Type" => "text/plain", "Origin" => "https://evil.example" }, JSON.generate(session_id: @session.id, prompt: "hi"))
        expect(status).to eq(403)
        expect(JSON.parse(body)["error"]).to eq("cross_origin")
        expect(wakes).to be_empty
        expect(Dir.glob(File.join(state_dir, "*", "input", "*"))).to be_empty
      end

      it "refuses any Origin, its own loopback one included" do
        start_bridge
        expect(raw("post", "/session/#{@session.id}/cancel",
                   { "Content-Type" => "application/json", "Origin" => "http://127.0.0.1:#{@bridge_port}" }, "{}").first).to eq(403)
        expect(raw("get", "/session/#{@session.id}/state", { "Origin" => "null" }).first).to eq(403)
      end

      it "refuses a read or a stream with a browser's Sec-Fetch-Site, and a foreign Host (DNS rebinding)" do
        start_bridge
        expect(raw("get", "/session/#{@session.id}/state", { "Sec-Fetch-Site" => "cross-site" }).first).to eq(403)
        expect(raw("get", "/session/#{@session.id}/stream", { "Sec-Fetch-Site" => "same-origin" }).first).to eq(403)
        expect(raw("get", "/session/#{@session.id}/state", { "Host" => "evil.example:#{@bridge_port}" }).first).to eq(403)
      end

      it "answers chi's own clients (no Origin, no Sec-Fetch-Site), without any CORS header" do
        start_bridge
        status, headers, = raw("get", "/session/#{@session.id}/state")
        expect(status).to eq(200)
        expect(headers.keys.grep(/access-control/i)).to be_empty
        expect(raw("get", "/session/#{@session.id}/state", { "Host" => "localhost:#{@bridge_port}" }).first).to eq(200)
      end

      it "no longer answers a CORS preflight" do
        start_bridge
        status, headers, = options_request
        expect(status).to eq(404)
        expect(headers.keys.grep(/access-control/i)).to be_empty
      end

      it "opens its event stream without any CORS header" do
        start_bridge
        sock = TCPSocket.new("127.0.0.1", @bridge_port)
        sock.write("GET /session/#{@session.id}/stream HTTP/1.1\r\nHost: 127.0.0.1:#{@bridge_port}\r\n" \
                   "X-Chi-Bridge: #{@bridge_secret}\r\n\r\n")
        head = +""
        head << sock.readpartial(4096) until head.include?("\r\n\r\n")
        sock.close
        expect(head).to start_with("HTTP/1.1 200")
        expect(head).not_to match(/access-control/i)
      end
    end

    it "answers 200 with the answer as an object (id, selected, freeform, selected_indices)" do
      start_bridge
      thread = Thread.new { @engine.open_question(question: "Pick", options: %w[Cats Dogs], multi_select: false) }
      thread.report_on_exception = false
      wait_for("the pending question") { @engine.pending_question }
      qid = @engine.pending_question.id

      status, resp, = post_answer(JSON.generate(id: qid, selected: ["Dogs"]))

      expect(status).to eq(200)
      expect(resp).to include("status" => "answered", "session_id" => @session.id)
      expect(resp["answer"]).to eq("id" => qid, "selected" => ["Dogs"], "freeform" => nil, "selected_indices" => [1])
      join!(thread, "the question")
    end

    it "answers 409 Conflict when the question is no longer pending (another client won)" do
      start_bridge
      status, resp, reason = post_answer(JSON.generate(id: "q-gone", selected: ["Cats"]))
      expect(status).to eq(409)
      expect(reason).to eq("Conflict")
      expect(resp["error"]).to eq("question_not_pending")
    end

    # The worker's own check of guardrails.parent_answers for an answer
    # marked as chi answer's: a direct POST with the marker is held to it too.
    it "refuses (403) a parent's allow beyond the worker's guardrails.parent_answers; the web's goes" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return("soft")
      start_bridge
      result = {}
      fields = { question: "execute: echo hi", options: ["Allow once", "Allow this call for the session", "Deny"],
                 multi_select: false, allow_freeform: true, kind: "approval",
                 approval: { tool: "execute", scopes: %w[once session] } }
      thread = Thread.new { result[:answer] = @engine.open_question(fields) }
      wait_for("the pending question") { @engine.pending_question }
      qid = @engine.pending_question.id

      status, resp, reason = post_answer(JSON.generate(id: qid, selected: ["Allow this call for the session"],
                                                       client_id: "cli:answer"))
      expect([status, reason, resp["error"], resp["reason"]]).to eq([403, "Forbidden", "parent_answer_refused", "permit_wide"])
      expect(resp["detail"]).to start_with("only Allow once (guardrails.parent_answers: soft) can be given here")
      expect(resp["detail"]).to end_with("deny it (--option Deny --text WHY), and tell your user")
      expect(@engine.pending_question).to have_attributes(id: qid, status: "pending")

      status, = post_answer(JSON.generate(id: qid, selected: ["Allow this call for the session"]))
      expect(status).to eq(200)
      join!(thread, "the question")
      expect(result[:answer].to_h).to include(selected_indices: [1])
    end

    it "reads only id, selected and freeform (no question_id, selection or nested answer alias)" do
      start_bridge
      allow(@engine.question_desk).to receive(:answer)
      ['{"question_id":"q1","selection":["A"]}', '{"answer":{"id":"q1","selected":["A"]}}'].each do |payload|
        status, resp, = post_answer(payload)
        expect([status, resp["error"]]).to eq([400, "missing_fields"]), payload
      end
      expect(@engine.question_desk).not_to have_received(:answer)
    end

    describe "an answer's deadline" do
      # An answer that waited in the socket while the worker was frozen: its
      # client has said it was not sent, and the question stays open.
      it "drops an answer whose deadline has passed and logs a warning" do
        start_bridge
        allow(@engine.question_desk).to receive(:answer)
        allow(Samagotchi::Log).to receive(:warn).and_call_original

        status, resp, = post_answer(JSON.generate(id: "q1", selected: ["A"], deadline: Time.now.to_f - 5))

        expect(status).to eq(408)
        expect(resp).to include("error" => "deadline_passed")
        expect(@engine.question_desk).not_to have_received(:answer)
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:bridge, "answer_expired", hash_including(sid: @session.id, late: be > 4))
      end

      it "takes an answer before its deadline, or with none" do
        start_bridge
        allow(@engine.question_desk).to receive(:answer)
          .and_return(Samagotchi::QuestionAnswer.new(id: "q1", selected: ["A"]))

        expect(post_answer(JSON.generate(id: "q1", selected: ["A"], deadline: Time.now.to_f + 25)).first).to eq(200)
        expect(post_answer(JSON.generate(id: "q1", selected: ["A"])).first).to eq(200)
        expect(@engine.question_desk).to have_received(:answer).twice
      end

      it "answers 400 for a deadline that is not a number" do
        start_bridge

        status, resp, = post_answer(JSON.generate(id: "q1", selected: ["A"], deadline: "soon"))

        expect(status).to eq(400)
        expect(resp["error"]).to eq("bad_deadline")
      end

      it "drops a dismissal whose deadline has passed: the question stays open" do
        start_bridge
        allow(@engine.question_desk).to receive(:cancel)
        allow(Samagotchi::Log).to receive(:warn).and_call_original
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/question/dismiss"),
                             JSON.generate(id: "q1", deadline: Time.now.to_f - 5), "Content-Type" => "application/json", **secret_header)

        expect(res.code).to eq("408")
        expect(JSON.parse(res.body)).to include("error" => "deadline_passed")
        expect(@engine.question_desk).not_to have_received(:cancel)
        expect(Samagotchi::Log).to have_received(:warn).with(:bridge, "dismiss_expired", hash_including(late: be > 4))
      end
    end

    describe "POST /session/:id/command" do
      def post_command(body)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/command"),
                             body, "Content-Type" => "application/json", **secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      it "queues a command for the worker and announces it, answering at once" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })

        status, body = post_command(JSON.generate(line: " /model x ", client_id: "tui:1"))

        expect(status).to eq(202)
        expect(queued).to eq([Samagotchi::QueuedCommand.new(command_id: body["command_id"], client_id: "tui:1", line: "/model x")])
        expect(seen).to eq([{ type: :command_queued, command_id: body["command_id"], client_id: "tui:1", line: "/model x",
                              event_seq: 1 }])
      end

      it "keeps /callback's address out of the line: the events say '/callback …', the worker runs the whole line" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })
        address = "http://127.0.0.1:5000/callback?code=ONE-TIME-CODE&state=s"

        post_command(JSON.generate(line: "/callback #{address}", client_id: "web:1"))
        post_turn(JSON.generate(session_id: @session.id, prompt: "/callback #{address}", client_id: "cli:send"))

        expect(queued.map(&:line)).to eq(["/callback …"] * 2)
        expect(queued.map(&:run_line)).to eq(["/callback #{address}"] * 2)
        expect(queued.first.inspect).not_to include("ONE-TIME-CODE")
        expect(seen.map { |e| e[:line] }).to eq(["/callback …"] * 2)
        expect(JSON.generate(seen)).not_to include("ONE-TIME-CODE")
      end

      it "never takes a /callback line as a message: with images, or from a sender that may not send commands" do
        start_bridge(on_command: ->(_) { raise "must not be called" })
        allow(@bridge).to receive(:enqueue_post_turn).and_raise("must not be queued")
        line = "/callback http://127.0.0.1:5000/callback?code=ONE-TIME-CODE&state=s"

        allow(Samagotchi::ImageStore).to receive(:check_refs).and_return([{ "id" => "a" * 32 }])
        status, body = post_turn(JSON.generate(session_id: @session.id, prompt: line, client_id: "web:1", images: [{ "id" => "a" * 32 }]))
        expect([status, body["error"]]).to eq([400, "private_command"])
        allow(Samagotchi::ImageStore).to receive(:check_refs).and_return([])
        status, body = post_turn(JSON.generate(session_id: @session.id, prompt: line, client_id: "delegate:abcd1234"))
        expect([status, body["error"]]).to eq([400, "private_command"])
        expect(JSON.generate(body)).not_to include("ONE-TIME-CODE")
      end

      # chi.command private: true: only a held POST /command runs it; every
      # other way in is refused with its name alone, nothing announced.
      describe "a private command" do
        let(:seen) { [] }
        let(:held) { [] }

        def register_private
          @engine.command_registry.register("/pshare", "invite", source: "b", anytime: true, private_command: true) { |_v| "x" }
          @engine.command_registry.register("/pub", "public", source: "b", anytime: true) { |_v| "x" }
          @engine.subscribe(observer: ->(e) { seen << e })
        end

        # A worker's on_command for a held command: a PrivateRun answered
        # with +result+ (nil: never).
        def answering(result)
          lambda do |command|
            held << command
            run = Samagotchi::PrivateRun.new
            run.deliver(result) if result
            run
          end
        end

        def ok(output, field: nil)
          Samagotchi::SessionCommands::Result.new(status: :ok, output: output, changed: [], field: field)
        end

        it "counts a wake: false look as no client activity (the idle timer stays), a plain held ask as some" do
          start_bridge(on_command: answering(ok("list")))
          register_private
          before = @bridge.last_client_activity_at

          status, = post_command(JSON.generate(line: "/pshare", client_id: "web:1", held: true, wake: false, values: { name: "a" }))
          expect(status).to eq(200)
          expect(@bridge.last_client_activity_at).to eq(before)

          post_command(JSON.generate(line: "/pshare", client_id: "web:1", held: true, values: { name: "a" }))
          expect(@bridge.last_client_activity_at).to be > before
        end

        it "runs a held request now and answers it in the reply, announcing nothing" do
          start_bridge(on_command: answering(ok("pecho answer: LINKMARK")))
          register_private
          web = { origin: "https://chi.example.com", identity_header: "X-Email", base: "http://10.0.0.2:4567/", lan: true,
                  later: "a key of 2a's" }

          status, body = post_command(JSON.generate(line: "/pshare NAMEMARK", client_id: "web:1", held: true, web: web))
          expect([status, body]).to eq([200, { "status" => "ok", "output" => "pecho answer: LINKMARK", "field" => nil, "reply" => nil }])
          status, = post_command(JSON.generate(line: "/pshare", client_id: "web:1", held: true, values: { name: "Bo" }))
          expect(status).to eq(200)

          expect(held.map { |c| [c.line, c.run_line, c.held, c.values] })
            .to eq([["/pshare …", "/pshare NAMEMARK", true, nil], ["/pshare", "/pshare", true, { "name" => "Bo" }]])
          # Kept whole and opaque: its keys are the link builder's.
          expect(held.first.web).to eq(JSON.parse(JSON.generate(web))).and be_frozen
          expect(held.last.web).to be_nil
          expect(seen).to be_empty
        end

        it "marks an answer core's fallback of the name gave (fallback: true): a panel says to restart" do
          start_bridge(on_command: answering(Samagotchi::SessionCommands::Result.new(status: :error, output: "/pfall: needs a bundle",
                                                                                     changed: [])))
          register_private
          @engine.command_registry.register("/pfall", "x", anytime: true, private_command: true, fallback: "needs a bundle") { |_v| "x" }
          expect(post_command(JSON.generate(line: "/pfall", client_id: "web:1", held: true, wake: false)))
            .to eq([200, { "status" => "error", "output" => "/pfall: needs a bundle", "field" => nil, "reply" => nil, "fallback" => true }])
        end

        it "answers an error with its field, 409 when four run, 504 when none came in time" do
          start_bridge(on_command: answering(Samagotchi::SessionCommands::Result.new(status: :error, output: "/pshare: cap: a number",
                                                                                     changed: [], field: "cap")),
                       private_wait: 0.05)
          register_private
          expect(post_command(JSON.generate(line: "/pshare A --cap x", client_id: "web:1", held: true)))
            .to eq([200, { "status" => "error", "output" => "/pshare: cap: a number", "field" => "cap", "reply" => nil }])

          @bridge.instance_variable_set(:@on_command, ->(_) { :busy })
          status, body = post_command(JSON.generate(line: "/pshare A", client_id: "web:1", held: true))
          expect([status, body["error"], body["detail"]]).to eq([409, "private_busy", "/pshare: 4 run already; try again in a moment"])

          @bridge.instance_variable_set(:@on_command, answering(nil))
          status, body = post_command(JSON.generate(line: "/pshare A", client_id: "web:1", held: true))
          expect([status, body["error"]]).to eq([504, "command_timeout"])
          expect(body["detail"]).to eq(Samagotchi::PrivateRun.timeout_words("/pshare", 0.05))
          expect(body["detail"]).to start_with("/pshare did not answer within 1 s. It may still finish")
          expect(seen).to be_empty
        end

        it "refuses it without held, as a message from every sender and with images: the name only, nothing queued" do
          start_bridge(on_command: ->(_) { raise "must not be called" })
          register_private
          allow(@bridge).to receive(:enqueue_post_turn).and_raise("must not be queued")
          refusal = "/pshare answers only where it was asked: type it in a chi terminal"

          status, body = post_command(JSON.generate(line: "/pshare NAMEMARK", client_id: "web:1"))
          expect([status, body]).to eq([400, { "error" => "private_command", "detail" => refusal }])
          %w[web:1 cli:send system:schedule:abc plugin delegate:abcd1234].each do |client_id|
            status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "/pshare NAMEMARK", client_id: client_id))
            expect([client_id, status, body]).to eq([client_id, 400, { "error" => "private_command", "detail" => refusal }])
          end
          # In any case: the name alone, as registered.
          %w[/PShare /PSHARE].each do |typed|
            status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "#{typed} NAMEMARK", client_id: "web:1"))
            expect([typed, status, body]).to eq([typed, 400, { "error" => "private_command", "detail" => refusal }])
            status, body = post_command(JSON.generate(line: "#{typed} NAMEMARK", client_id: "web:1"))
            expect([typed, status, body]).to eq([typed, 400, { "error" => "private_command", "detail" => refusal }])
          end
          allow(Samagotchi::ImageStore).to receive(:check_refs).and_return([{ "id" => "a" * 32 }])
          status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "/pshare NAMEMARK", client_id: "system:schedule:abc",
                                                 images: [{ "id" => "a" * 32 }]))
          expect([status, body["error"]]).to eq([400, "private_command"])
          expect(seen).to be_empty
        end

        it "refuses a participant's, values beside words, and values for a public command" do
          start_bridge(on_command: ->(_) { raise "must not be called" })
          register_private

          status, = post_command(JSON.generate(line: "/pshare A", client_id: "participant:p_ab12cd", held: true))
          expect(status).to eq(403)
          status, body = post_command(JSON.generate(line: "/pshare A", client_id: "web:1", held: true, values: { name: "B" }))
          expect([status, body["error"]]).to eq([400, "bad_values"])
          status, body = post_command(JSON.generate(line: "/pshare", client_id: "web:1", held: true, values: "B"))
          expect([status, body["error"]]).to eq([400, "bad_values"])
          status, body = post_command(JSON.generate(line: "/pub", client_id: "web:1", values: { a: 1 }))
          expect([status, body["error"]]).to eq([400, "bad_values"])
        end

        it "refuses the worker's own queue_command, announcing the hidden line and recording the outcome" do
          start_bridge(on_command: ->(_) { raise "must not be called" })
          register_private
          enqueued = Samagotchi::SessionInbox.new_enqueued_id
          allow(Samagotchi::TurnCheckpoint).to receive(:record_command_outcome)

          @bridge.queue_command("/pshare NAMEMARK", client_id: "cli:send", enqueued_id: enqueued)
          @bridge.queue_command("/callback http://x/cb?code=ONE", client_id: "plugin", refused: true)

          expect(seen.map { |e| e.slice(:type, :line, :status, :error) }).to eq(
            [{ type: :command_ran, line: "/pshare …", status: "error", error: "private_command" },
             { type: :command_ran, line: "/callback …", status: "error", error: "private_command" }]
          )
          expect(JSON.generate(seen)).not_to include("NAMEMARK", "code=ONE")
          expect(Samagotchi::TurnCheckpoint).to have_received(:record_command_outcome)
            .with(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), enqueued, status: "error")
        end
      end

      it "refuses what isn't a session command, bad JSON and other sessions" do
        start_bridge(on_command: ->(_) { raise "must not be called" })

        expect(post_command(JSON.generate(line: "hello")).first).to eq(400)
        expect(post_command(JSON.generate(line: "/foo")).last["detail"]).to eq("not a session command: /foo (known: !<cmd>, !rollback, /bundle, /callback, /context, /continue, /driver, " \
                                                 "/edits, /guardrails, /help, /llm-context, /model, /models, /objectives, /parent-answers, /reasoning-history, /recap, /reload, /running, /thinking, /title, /toolkit, /working-set; /help lists them)")
        expect(post_command(JSON.generate(line: "/recap")).first).to eq(400)
        expect(post_command("{nope").first).to eq(400)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/other/command"),
                             JSON.generate(line: "/model"), "Content-Type" => "application/json", **secret_header)
        expect(res.code).to eq("404")
      end

      # chi send -m "/model x", chi -p "/model x", a web page whose command
      # list lags: a session command sent as a prompt runs as the command.
      it "runs a session command sent as a turn as the command, not as a prompt" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })
        @engine.command_registry.register("/hello", "greet", source: "sample-plugin") { |_args| "hi" }
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })

        status, body = post_turn(JSON.generate(session_id: @session.id, prompt: " /model x ", client_id: "cli:send"))
        _, plugin = post_turn(JSON.generate(session_id: @session.id, prompt: "/hello there", client_id: "cli:send"))

        expect(status).to eq(202)
        expect(body).to include("status" => "accepted", "command_id" => be_a(String))
        expect(body).not_to have_key("enqueued_id")
        expect(queued.map { |c| c.to_h.slice(:command_id, :client_id, :line) })
          .to eq([{ command_id: body["command_id"], client_id: "cli:send", line: "/model x" },
                  { command_id: plugin["command_id"], client_id: "cli:send", line: "/hello there" }])
        expect(seen.map { |e| e[:type] }).to eq(%i[command_queued command_queued])
        input_dir = File.join(Samagotchi::Session.session_dir(@session.id, state_dir: state_dir), "input")
        expect(Dir.exist?(input_dir) ? Dir.children(input_dir) : []).to be_empty
      end

      # Every sender names itself: a turn from none is prose (ClientId::NONE
      # is never the owner's), its shell line refused.
      it "keeps a session command sent as a turn naming no sender a prompt, and refuses its shell line" do
        start_bridge(on_command: ->(_) { raise "must not be called" })

        status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "/model x"))
        expect([status, body.keys]).to eq([202, %w[status enqueued_id session_id delivery]])
        status, body = post_turn(JSON.generate(session_id: @session.id, prompt: "!ls"))
        expect([status, body["error"]]).to eq([403, Samagotchi::CommandIntake::REFUSED_ERROR])
      end

      # As the TUIs send them: an unknown /word goes to the model.
      it "keeps a turn that only looks like a command a prompt: an unknown /word, a path" do
        start_bridge(on_command: ->(_) { raise "must not be called" })

        ["/usr/bin is slow", "/foo bar", "/modelx"].each do |prompt|
          status, body = post_turn(JSON.generate(session_id: @session.id, prompt: prompt))
          expect([status, body.keys]).to eq([202, %w[status enqueued_id session_id delivery]])
        end
      end

      it "takes the Engine's plugin commands too (a card's action)" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })
        @engine.command_registry.register("/hello", "greet", source: "sample-plugin") { |_args| "hi" }

        expect(post_command(JSON.generate(line: "/hello again", client_id: "web:1")).first).to eq(202)
        expect(queued.map(&:line)).to eq(["/hello again"])
      end

      it "names the Engine's commands in its snapshot, plugins' too" do
        start_bridge
        @engine.command_registry.register("/hello", "greet", anytime: true, source: "sample-plugin") { |_args| "hi" }

        commands = @bridge.snapshot[:commands]
        expect(commands.map { |c| c[:name] }).to include("/model", "/stats", "/hello")
        expect(commands.find { |c| c[:name] == "/hello" })
          .to eq(name: "/hello", description: "greet", anytime: true, mid_turn: "anytime", local: false, uis: nil,
                 source: "sample-plugin")
      end

      it "carries a plugin command's annotation actions in its snapshot" do
        start_bridge
        annotation = Samagotchi::Commands::Registry::Annotation.new(label: "Ask", line: "/hello there", template: "{quote}",
                                                                    sends: false)
        @engine.command_registry.register("/hello", "greet", source: "sample-plugin", annotations: [annotation]) { |_args| "hi" }

        listed = @bridge.snapshot[:commands].find { |c| c[:name] == "/hello" }
        expect(listed[:annotations]).to eq([{ label: "Ask", line: "/hello there", template: "{quote}", send: false }])
      end

      it "answers 501 when nothing runs commands (a Bridge without a worker loop)" do
        start_bridge

        expect(post_command(JSON.generate(line: "/model"))).to eq([501, { "error" => "commands_unavailable" }])
      end

      # A command that waited in the socket while the worker was frozen: its
      # client has said it didn't run (a shell line must not run late).
      it "drops a command whose deadline has passed: not queued or announced, and a warning logged" do
        start_bridge(on_command: ->(_) { raise "must not be called" })
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })
        allow(Samagotchi::Log).to receive(:warn).and_call_original
        allow(@engine.event_log).to receive(:synchronize).and_call_original

        status, resp = post_command(JSON.generate(line: "!echo STALE", client_id: "web:1", deadline: Time.now.to_f - 5))

        expect(status).to eq(408)
        expect(resp).to include("error" => "deadline_passed")
        expect(seen).to be_empty
        expect(@engine.event_log).to have_received(:synchronize)
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:bridge, "command_expired", hash_including(sid: @session.id, client_id: "web:1", late: be > 4))
      end

      # The real client against a worker that reads the request only after
      # the client gave up (its event log held past the read timeout).
      it "never runs a command its BridgeClient timed out on" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })
        dropped = Queue.new
        allow(Samagotchi::Log).to receive(:warn).and_wrap_original do |original, *args, **kw|
          dropped << args[1] if args[1] == "command_expired"
          original.call(*args, **kw)
        end
        held = Queue.new
        release = Queue.new
        # The event log held until the client gave up (past its read timeout).
        holder = Thread.new { @engine.synchronize_events { held << true; release.pop } }
        held.pop
        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret, read_timeout: 0.5)

        expect { client.post_command(line: "!echo STALE", client_id: "tui:1") }.to raise_error(Errno::ETIMEDOUT)
        release << true
        holder.join

        expect(pop!(dropped, "the dropped command")).to eq("command_expired")
        expect(queued).to be_empty
      ensure
        release&.push(true)
        holder&.join
      end

      it "queues a command before its deadline" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })

        status, = post_command(JSON.generate(line: "/model", client_id: "web:1", deadline: Time.now.to_f + 25))

        expect(status).to eq(202)
        expect(queued.size).to eq(1)
      end

      # The explicit command route takes the owner's senders and chi
      # answer's only (CommandIntake.allowed?), as a command sent as a message.
      it "refuses a command from a named sender that may not send one (403, one text each), runs the owner's" do
        queued = []
        start_bridge(on_command: ->(command) { queued << command })

        # switch:probe too: the worker's own line for the agent's plugin switch
        # (plan D) never comes in from outside, /reload least of all.
        %w[participant:p_1 review:p_1 delegate:abcd1234 plugin system:schedule:s1 other:1 switch:probe].each do |client_id|
          status, resp = post_command(JSON.generate(line: "/model", client_id: client_id))
          _, reload = post_command(JSON.generate(line: "/reload probe --to abcd --yes", client_id: client_id))
          expect(reload["detail"]).to eq(Samagotchi::CommandIntake::COMMAND_REFUSED), client_id
          expect([status, resp]).to eq([403, { "error" => Samagotchi::CommandIntake::REFUSED_ERROR,
                                               "detail" => Samagotchi::CommandIntake::COMMAND_REFUSED }]), client_id
          _, shell = post_command(JSON.generate(line: "!ls", client_id: client_id))
          expect(shell["detail"]).to eq(Samagotchi::CommandIntake::REFUSED), client_id
        end
        expect(queued).to be_empty

        %w[web:1 tui:9 tui:9@host cli:send cli:answer].each do |client_id|
          expect(post_command(JSON.generate(line: "/model", client_id: client_id)).first).to eq(202), client_id
        end
        expect(queued.map(&:client_id)).to eq(%w[web:1 tui:9 tui:9@host cli:send cli:answer])
      end

      # Every sender names itself: a command from none runs nothing.
      it "answers 400 to a command that names no sender, and queues nothing" do
        start_bridge(on_command: ->(_) { raise "must not be called" })

        [JSON.generate(line: "/model"), JSON.generate(line: "/model", client_id: ""), JSON.generate(line: "!ls", client_id: nil)].each do |body|
          status, resp = post_command(body)
          expect([status, resp]).to eq([400, { "error" => "missing_client_id", "detail" => described_class::UNNAMED_COMMAND }])
        end
      end

      it "answers 400 for a deadline that is not a number" do
        start_bridge(on_command: ->(_) { raise "must not be called" })

        status, resp = post_command(JSON.generate(line: "/model", client_id: "web:1", deadline: "soon"))

        expect(status).to eq(400)
        expect(resp["error"]).to eq("bad_deadline")
      end
    end

    describe "POST /session/:id/recap" do
      def post_recap(session_id: @session.id)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{session_id}/recap"), "{}",
                             "Content-Type" => "application/json", **secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      it "answers with the saved recap and asks for a new one" do
        start_bridge
        recap = instance_double(Samagotchi::IdleRecap, min_user_turns: 2)
        allow(@engine).to receive(:recap).and_return(recap)
        allow(@engine).to receive(:saved_recap).and_return({ text: "We set up Bluefin.", covered: 4, turns_since: 1, created_at: "t" })
        allow(@engine).to receive(:request_recap).and_return(:started)

        expect(post_recap).to eq([200, { "enabled" => true, "min_user_turns" => 2, "request" => "started",
                                         "saved" => { "text" => "We set up Bluefin.", "covered" => 4, "turns_since" => 1, "created_at" => "t" } }])
      end

      it "says when recap is off, and 404s other sessions" do
        start_bridge
        allow(@engine).to receive(:recap).and_return(nil)

        expect(post_recap).to eq([200, { "enabled" => false, "session_off" => false }])
        allow(@engine).to receive(:recap_override).and_return(false)
        expect(post_recap).to eq([200, { "enabled" => false, "session_off" => true }])
        expect(post_recap(session_id: "other").first).to eq(404)
      end
    end

    describe "POST /session/:id/exit" do
      def post_exit(body, session_id: @session.id)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{session_id}/exit"),
                             body, "Content-Type" => "application/json", **secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      it "asks the worker with the event log held and answers exiting" do
        asked = []
        start_bridge(on_exit_request: ->(client_id, **) { (asked << client_id) && nil })
        allow(@engine.event_log).to receive(:synchronize).and_call_original

        expect(post_exit(JSON.generate(client_id: "tui:1"))).to eq([200, { "status" => "exiting", "session_id" => @session.id }])
        expect(asked).to eq(["tui:1"])
        expect(@engine.event_log).to have_received(:synchronize)
      end

      it "tells the worker when the exit is to delete the session" do
        asked = []
        start_bridge(on_exit_request: ->(client_id, delete: false) { (asked << [client_id, delete]) && nil })
        post_exit(JSON.generate(client_id: "tui:1", delete: true))
        post_exit(JSON.generate(client_id: "tui:2"))
        expect(asked).to eq([["tui:1", true], ["tui:2", false]])
      end

      it "asks for a restart with restart: true and answers restarting, never discard" do
        asked = []
        start_bridge(on_exit_request: ->(client_id, **opts) { (asked << [client_id, opts]) && nil },
                     exit_discards: -> { raise "must not be called" })

        expect(post_exit(JSON.generate(client_id: "web:1", restart: true)))
          .to eq([200, { "status" => "restarting", "session_id" => @session.id }])
        expect(asked).to eq([["web:1", { delete: false, restart: true }]])
      end

      it "says whether the worker will delete the session as empty" do
        start_bridge(on_exit_request: ->(_, **) {}, exit_discards: -> { true })

        expect(post_exit(JSON.generate(client_id: "tui:1")))
          .to eq([200, { "status" => "exiting", "session_id" => @session.id, "discard" => true }])
      end

      it "drops an exit read after its deadline: the worker is not asked, and a warning logged" do
        start_bridge(on_exit_request: ->(_, **) { raise "must not be called" })
        allow(Samagotchi::Log).to receive(:warn).and_call_original
        allow(@engine.event_log).to receive(:synchronize).and_call_original

        status, resp = post_exit(JSON.generate(client_id: "tui:1", deadline: Time.now.to_f - 5))

        expect(status).to eq(408)
        expect(resp).to include("error" => "deadline_passed")
        expect(@engine.event_log).to have_received(:synchronize)
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:bridge, "exit_expired", hash_including(sid: @session.id, client_id: "tui:1", late: be > 4))
        expect(post_exit(JSON.generate(client_id: "tui:1", deadline: "soon")).first).to eq(400)
      end

      it "answers 409 with what keeps the worker up" do
        start_bridge(on_exit_request: ->(_, **) { Samagotchi::WorkerIdleExit::Hold.new(reason: :client_connected) })

        expect(post_exit(JSON.generate(client_id: "tui:1")))
          .to eq([409, { "status" => "held", "reason" => "client_connected", "session_id" => @session.id }])
      end

      it "names the background tasks a finish wake waits for when they hold it" do
        tasks = [{ id: "t1", command: "rails s" }]
        start_bridge(on_exit_request: lambda { |_, **|
          Samagotchi::WorkerIdleExit::Hold.new(reason: :background_tasks, tasks: tasks, hint: "stop them")
        })

        expect(post_exit(JSON.generate(client_id: "tui:1")))
          .to eq([409, { "status" => "held", "reason" => "background_tasks",
                         "tasks" => [{ "id" => "t1", "command" => "rails s" }], "hint" => "stop them",
                         "session_id" => @session.id }])
      end

      it "refuses bad JSON and other sessions" do
        start_bridge(on_exit_request: ->(_, **) { raise "must not be called" })

        expect(post_exit("{nope").first).to eq(400)
        expect(post_exit(JSON.generate(client_id: "tui:1"), session_id: "other"))
          .to eq([404, { "error" => "unknown_session" }])
      end

      it "answers 501 when no worker loop takes the request" do
        start_bridge

        expect(post_exit(JSON.generate(client_id: "tui:1"))).to eq([501, { "error" => "exit_unavailable" }])
      end

      it "passes stop: \"all\" to the worker, and nothing when the body says no stop" do
        asked = []
        start_bridge(on_exit_request: ->(client_id, **opts) { (asked << [client_id, opts.fetch(:stop, false)]) && nil })

        expect(post_exit(JSON.generate(client_id: "tui:1", stop: "all")).first).to eq(200)
        expect(post_exit(JSON.generate(client_id: "tui:1", stop: "everything")).first).to eq(200)

        expect(asked).to eq([["tui:1", true], ["tui:1", false]])
      end

      it "lists what the user can stop when only that holds the worker" do
        start_bridge(on_exit_request: lambda { |_, **|
          Samagotchi::WorkerIdleExit::Hold.new(
            reason: :reminders,
            holds: [Samagotchi::WorkerIdleExit::StoppableHold.new(kind: :reminders, items: [
              Samagotchi::WorkerIdleExit::HoldItem.new(id: "api_health", label: "api_health", detail: "every 20m")
            ])]
          )
        })

        expect(post_exit(JSON.generate(client_id: "tui:1")))
          .to eq([409, { "status" => "held", "reason" => "reminders", "session_id" => @session.id,
                         "holds" => [{ "kind" => "reminders",
                                       "items" => [{ "id" => "api_health", "label" => "api_health",
                                                     "detail" => "every 20m" }] }] }])
      end

      it "says what a stop-all exit stopped" do
        start_bridge(on_exit_request: ->(_, **) {},
                     exit_stopped: lambda {
                       Samagotchi::HoldStop::Stopped.new(reminders: ["api_health"], tasks: ["rails s"],
                                                         delegates: [])
                     })

        expect(post_exit(JSON.generate(client_id: "tui:1", stop: "all")))
          .to eq([200, { "status" => "exiting", "session_id" => @session.id,
                         "stopped" => { "reminders" => ["api_health"], "tasks" => ["rails s"], "delegates" => [] } }])
      end

      it "reads the stopped list with the event log held, so a later exit's list is not its 200's" do
        mine = Samagotchi::HoldStop::Stopped.new(reminders: ["mine"], tasks: [], delegates: [])
        later = Samagotchi::HoldStop::Stopped.new(reminders: ["later"], tasks: [], delegates: [])
        list = mine
        # exit_discards runs after the event log is let go, so the swap stands
        # for a concurrent exit's stop-all landing there: only a read made
        # inside the log's block escapes it.
        start_bridge(on_exit_request: ->(_, **) {},
                     exit_discards: -> { list = later and false },
                     exit_stopped: -> { list })

        expect(post_exit(JSON.generate(client_id: "tui:1", stop: "all")))
          .to eq([200, { "status" => "exiting", "session_id" => @session.id, "discard" => false,
                         "stopped" => { "reminders" => ["mine"], "tasks" => [], "delegates" => [] } }])
      end

      it "reads no stopped list for a restart" do
        start_bridge(on_exit_request: ->(_, **) {}, exit_stopped: -> { raise "read for a restart" })

        expect(post_exit(JSON.generate(client_id: "tui:1", restart: true)))
          .to eq([200, { "status" => "restarting", "session_id" => @session.id }])
      end
    end

    describe "GET /session/:id/holds and POST /session/:id/holds/stop (the web's Stop asks first)" do
      def get_holds(session_id: @session.id)
        res = Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{session_id}/holds"), secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      def post_stop_holds(session_id: @session.id)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{session_id}/holds/stop"),
                             "{}", "Content-Type" => "application/json", **secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      def holds
        [Samagotchi::WorkerIdleExit::StoppableHold.new(kind: :background_tasks, items: [
          Samagotchi::WorkerIdleExit::HoldItem.new(id: "t1", label: "npm test", detail: "3m")
        ])]
      end

      it "answers with what the user can stop, in the same shape as the exit 409's holds" do
        start_bridge(on_holds: -> { holds })

        expect(get_holds).to eq([200, { "session_id" => @session.id,
                                        "holds" => [{ "kind" => "background_tasks",
                                                      "items" => [{ "id" => "t1", "label" => "npm test",
                                                                    "detail" => "3m" }] }] }])
      end

      it "answers with no holds when the worker has nothing stoppable" do
        start_bridge(on_holds: -> { [] })

        expect(get_holds).to eq([200, { "session_id" => @session.id }])
      end

      it "refuses another session's holds" do
        start_bridge(on_holds: -> { holds })

        expect(get_holds(session_id: "other")).to eq([404, { "error" => "unknown_session" }])
        expect(post_stop_holds(session_id: "other")).to eq([404, { "error" => "unknown_session" }])
      end

      it "stops everything the user can, without the worker exiting, and says what went" do
        stopped = false
        start_bridge(on_holds: -> { holds }, on_holds_stop: lambda {
          stopped = true
          Samagotchi::HoldStop::Stopped.new(reminders: ["api_health"], tasks: ["npm test"], delegates: ["ab12cd34"])
        })

        expect(post_stop_holds).to eq([200, { "status" => "stopped", "session_id" => @session.id,
                                              "stopped" => { "reminders" => ["api_health"], "tasks" => ["npm test"],
                                                             "delegates" => ["ab12cd34"] } }])
        expect(stopped).to be true
        expect(@bridge).not_to be_stopped
      end

      it "answers 501 when this worker has no holds step" do
        start_bridge

        expect(get_holds).to eq([501, { "error" => "holds_unavailable" }])
        expect(post_stop_holds).to eq([501, { "error" => "holds_unavailable" }])
      end
    end

    describe "GET /session/:id/activity (what a schedule tick asks a live worker)" do
      def get_activity(session_id: @session.id, header: secret_header)
        res = Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{session_id}/activity"), header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      it "answers with the snapshot, small enough for a tick to read, and BridgeClient reads it" do
        start_bridge(on_activity: lambda {
          { turn_running: true, input_pending: false, awaiting_continue: false,
            open_streams: 2, reminders: 1, tasks_holding: 0 }
        })

        status, body = get_activity
        expect(status).to eq(200)
        expect(body).to eq({ "session_id" => @session.id, "turn_running" => true, "input_pending" => false,
                             "awaiting_continue" => false, "open_streams" => 2, "reminders" => 1, "tasks_holding" => 0 })
        expect(JSON.generate(body).bytesize).to be < 300

        client = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret)
        expect(client.get("activity")).to eq([200, body])
      end

      it "refuses without the secret, answers 501 with no snapshot step, and 404 for another session" do
        start_bridge(on_activity: -> { { turn_running: false } })

        expect(Net::HTTP.get_response(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/activity")).code.to_i).to eq(403)
        expect(get_activity(session_id: "other")).to eq([404, { "error" => "unknown_session" }])

        @bridge.stop
        start_bridge
        expect(get_activity).to eq([501, { "error" => "activity_unavailable" }])
      end
    end

    describe "POST /session/:id/question/dismiss" do
      def post_dismiss(body)
        res = Net::HTTP.post(URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/question/dismiss"),
                             body, "Content-Type" => "application/json", **secret_header)
        [res.code.to_i, JSON.parse(res.body)]
      end

      # A turn whose tool asks a question and waits; returns what the tool got.
      def ask_in_turn
        tool_result = Queue.new
        allow(backend).to receive(:complete) do |messages:, **_kwargs|
          tool_result << @engine.request_question(question: "Which?", options: %w[A B])
          Samagotchi::LLM::ModelResult.new(text: "done", conversation: messages, exhausted: false,
                                           pending_tool_calls: false, tool_activity: [])
        end
        @turn = Thread.new { run_turn_sync(@engine, @session, "ask me") }
        wait_for("the pending question") { @engine.pending_question }
        tool_result
      end

      after { join!(@turn, "the asking turn") if @turn }

      it "dismisses the question it names: the tool returns and every UI is told" do
        start_bridge
        seen = []
        @engine.subscribe(observer: ->(e) { seen << e })
        tool_result = ask_in_turn
        id = @engine.pending_question.id

        status, resp = post_dismiss(JSON.generate(id: id))

        expect(status).to eq(200)
        expect(resp).to include("status" => "dismissed", "id" => id)
        expect(JSON.parse(pop!(tool_result, "the tool's result"))).to include("id" => id)
        expect(seen).to include(hash_including(type: :question_cancelled, id: id, reason: "dismissed"))
      end

      it "ends the mark that nobody is there, but not when a parent agent dismisses (chi answer)" do
        start_bridge
        marks = [{ client_id: "cli:answer" }, {}].map do |from|
          tool_result = ask_in_turn
          @session.unattended = true
          expect(post_dismiss(JSON.generate(id: @engine.pending_question.id, **from)).first).to eq(200)
          pop!(tool_result, "the tool's result")
          join!(@turn, "the asking turn")
          @session.unattended
        end
        expect(marks).to eq([true, nil])
      end

      it "answers 409 and leaves the question open for a stale id" do
        start_bridge
        tool_result = ask_in_turn
        id = @engine.pending_question.id

        status, resp = post_dismiss(JSON.generate(id: "an-older-question"))

        expect(status).to eq(409)
        expect(resp["error"]).to eq("question_not_pending")
        expect(@engine.pending_question).to have_attributes(id: id, status: "pending")
        @engine.answer_question(id: id, selected: ["A"])
        expect(JSON.parse(pop!(tool_result, "the tool's result"))).to include("selected" => ["A"])
      end

      it "carries a question asked between turns in its snapshot's top level (the turn accumulator drops it)" do
        start_bridge
        id = @engine.post_question({ kind: "continue", question: "Continue?", options: %w[Continue Stop],
                                     multi_select: false, allow_freeform: true }, on_answer: ->(_a, client_id:) {}).id

        snap = Samagotchi::BridgeClient.new(session_id: @session.id, port: @bridge_port, secret: @bridge_secret).get_json("snapshot")["snapshot"]
        expect(snap["current_turn"]).to be_nil
        expect(snap["pending_question"]).to include("id" => id, "kind" => "continue")
      end

      it "answers 409 not_dismissable for a standing question (the step limit's): it stays open" do
        start_bridge
        id = @engine.post_question({ kind: "continue", question: "Continue?", options: %w[Continue Stop],
                                     multi_select: false, allow_freeform: true }, on_answer: ->(_a, client_id:) {}).id

        status, resp = post_dismiss(JSON.generate(id: id))

        expect(status).to eq(409)
        expect(resp).to eq("error" => "not_dismissable", "detail" => "answer Continue or Stop")
        expect(@engine.pending_question).to have_attributes(id: id, status: "pending")
      end

      it "answers 409 with no question pending, and 400 without an id" do
        start_bridge

        expect(post_dismiss(JSON.generate(id: "q1")).first).to eq(409)
        expect(post_dismiss(JSON.generate({})).first).to eq(400)
      end
    end
  end

  # Drive a turn on a fresh engine while the SSE client reads concurrently.
  def engine_run_turn_events(prompt, raw_event)
    stub_backend_emit(raw_event)
    run_turn_sync(@engine, @session, prompt)
  end

  def post_turn(body)
    uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/turn")
    req = Net::HTTP::Post.new(uri)
    req["Content-Type"] = "application/json"
    req["X-Chi-Bridge"] = @bridge_secret
    req.body = body
    res = Net::HTTP.start("127.0.0.1", @bridge_port, open_timeout: 2, read_timeout: 2) { |h| h.request(req) }
    [res.code.to_i, JSON.parse(res.body)]
  end

  def post_answer(body)
    uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/answer")
    req = Net::HTTP::Post.new(uri)
    req["Content-Type"] = "application/json"
    req["X-Chi-Bridge"] = @bridge_secret
    req.body = body
    res = Net::HTTP.start("127.0.0.1", @bridge_port, open_timeout: 2, read_timeout: 2) { |h| h.request(req) }
    [res.code.to_i, JSON.parse(res.body), res.message]
  end

  def get_state
    get_state_for(@session.id)
  end

  # The header every request to the Bridge carries (Bridge#secret_ok?).
  def secret_header = { "X-Chi-Bridge" => @bridge_secret }

  def get_state_for(sid)
    uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{sid}/state")
    res = Net::HTTP.get_response(uri, secret_header)
    [res.code.to_i, JSON.parse(res.body)]
  end

  def options_request
    uri = URI("http://127.0.0.1:#{@bridge_port}/session/#{@session.id}/turn")
    req = Net::HTTP::Options.new(uri)
    req["X-Chi-Bridge"] = @bridge_secret
    res = Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 2) { |h| h.request(req) }
    [res.code.to_i, res.to_hash, res.body]
  end
end
