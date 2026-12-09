# frozen_string_literal: true

require "spec_helper"
require "socket"
require "stringio"

require "rack/mock"
require "samagotchi/web/app"

# The stream proxy: the Bridge's bytes unchanged, the owner's stream and a
# participant's audience alike (a participant's is the worker's own
# projected copy: spec/web/participant_audience_stream_spec.rb).
RSpec.describe Samagotchi::Web::App, "stream proxy" do
  let(:frames) { "id: 1\r\nevent: a\r\ndata: {}\r\n\r\nid: 2\r\nevent: b\r\ndata: {}\r\n\r\n" }

  # A Bridge that answers one stream: its headers, +frames+, then EOF.
  def with_bridge
    server = TCPServer.new("127.0.0.1", 0)
    accepter = Thread.new do
      conn = server.accept
      conn.readpartial(16_384)
      conn.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n#{frames}")
      conn.close
    end
    accepter.report_on_exception = false
    yield server.local_address.ip_port
  ensure
    join!(accepter, "the fake Bridge's stream") if accepter
    server&.close
  end

  def streamed
    with_bridge do |port|
      client = Samagotchi::BridgeClient.new(session_id: "s1", port: port, secret: nil)
      opened = client.open_stream
      body = described_class::ProxyStreamBody.new(client: client, opened: opened, query: "", headers: {})
      out = []
      body.each { |chunk| out << chunk } # rubocop:disable Style/MapIntoArray -- a Rack body: #each only, no #map
      out.join
    end
  end

  it "passes the Bridge's bytes through unchanged" do
    expect(streamed).to eq(frames)
  end

  # The hijack's check of the browser's socket at each STREAM_POLL wait
  # (end to end: spec/web/stream_hangup_spec.rb).
  describe "ProxyStreamBody.peer_open?" do
    subject(:peer_open) { ->(io) { described_class::ProxyStreamBody.peer_open?(io) } }

    it "is true for an open socket with nothing to read" do
      ours, theirs = UNIXSocket.pair
      expect(peer_open.call(ours)).to be(true)
    ensure
      [ours, theirs].each { |sock| sock&.close }
    end

    it "is false once the other end closed" do
      ours, theirs = UNIXSocket.pair
      theirs.close
      expect(peer_open.call(ours)).to be(false)
    ensure
      ours&.close
    end

    it "drops bytes the other end sent and stays true while it is open" do
      ours, theirs = UNIXSocket.pair
      theirs.write("GET / HTTP/1.1\r\n\r\n")
      expect(peer_open.call(ours)).to be(true)
      expect(ours.read_nonblock(16, exception: false)).to eq(:wait_readable)
    ensure
      [ours, theirs].each { |sock| sock&.close }
    end

    it "is true for what isn't a socket (a spec's StringIO, a pipe's writer)" do
      reader, writer = IO.pipe
      expect(peer_open.call(StringIO.new)).to be(true)
      expect(peer_open.call(writer)).to be(true)
    ensure
      [reader, writer].each { |io| io&.close }
    end
  end
end
