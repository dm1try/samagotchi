# frozen_string_literal: true

require "spec_helper"
require "socket"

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
end
