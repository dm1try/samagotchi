# frozen_string_literal: true

require "spec_helper"
require "socket"
require "samagotchi/bridge"
require "samagotchi/session_observer"

# The hang-up watcher must not outlive #serve!: the caller closes the socket
# as soon as #serve! returns, and closing an IO under a thread still blocked
# in wait_readable is a known VM-crash pattern (CI's macOS Ruby 3.4 job
# segfaulted on it; #close! — an audience's poison/detach — made the path run
# far more often). These specs pin the ordering: however #serve! ends, its
# watcher is dead when it returns. They cannot reproduce the segfault itself.
RSpec.describe Samagotchi::Bridge::SSEWriter do
  # A UNIX socket pair: #serve! writes its frames to +io+ while the watcher
  # reads the same +io+ and blocks in wait_readable while +peer+ stays open
  # and silent (a client sends nothing after its request).
  let(:sockets) { Socket.pair(:UNIX, Socket::SOCK_STREAM, 0) }
  let(:io) { sockets.first }
  let(:peer) { sockets.last }

  after { sockets.each { |sock| sock.close unless sock.closed? } }

  def writer
    described_class.new(event_log: Samagotchi::SessionObserver.new, ring: Samagotchi::Bridge::RingBuffer.new(capacity: 8),
                        session_id: "s", heartbeat_interval: 15.0)
  end

  # Records the watcher thread serve! starts, from inside #watch_hangup.
  def captured_watchers(w)
    watchers = []
    allow(w).to receive(:watch_hangup).and_wrap_original do |method, *args|
      watchers << method.call(*args)
      watchers.last
    end
    watchers
  end

  # #serve! on its own thread, up to its idle pop (subscribed, watcher up).
  def serve_in_thread(w)
    thread = Thread.new { w.serve!(io) }
    wait_for("the writer subscribed") { w.instance_variable_get(:@handle) }
    thread
  end

  it "leaves the watcher dead after #close! ends #serve!" do
    w = writer
    watchers = captured_watchers(w)
    serve = serve_in_thread(w)
    watcher = watchers.fetch(0)
    expect(watcher).to be_alive

    w.close!
    join!(serve, "serve!")
    expect(watcher).not_to be_alive
  end

  it "leaves the watcher dead after a client hang-up ends #serve!" do
    w = writer
    watchers = captured_watchers(w)
    serve = serve_in_thread(w)
    watcher = watchers.fetch(0)
    expect(watcher).to be_alive

    peer.close # the client hangs up: the watcher reads EOF and wakes #drain!
    join!(serve, "serve!")
    expect(watcher).not_to be_alive
  end

  it "keeps the watcher dead across 50 quick open/close cycles" do
    baseline = Thread.list
    50.times do
      w = writer
      watchers = captured_watchers(w)
      serve = serve_in_thread(w)
      watcher = watchers.fetch(0)
      w.close!
      join!(serve, "serve!")
      expect(watcher).not_to be_alive
    end
    # The baseline is the threads alive at the start, not a count: a thread
    # another example left exiting mid-example can't fail this, while one
    # of this example's is still alive.
    expect((Thread.list - baseline).select { |thread| thread.alive? }).to be_empty
  end
end
