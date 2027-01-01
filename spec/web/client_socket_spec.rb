# frozen_string_literal: true

require "spec_helper"
require "socket"

require "samagotchi/web/client_socket"
require "samagotchi/web/server"

# Whether a request's client is still there when its answer goes out, over
# real sockets: a hang-up must read as one, and doubt as one too.
RSpec.describe Samagotchi::Web::ClientSocket do
  around do |example|
    server = TCPServer.new("127.0.0.1", 0)
    @client = TCPSocket.new("127.0.0.1", server.addr[1])
    @served = server.accept
    example.run
  ensure
    [@client, @served, server].each { |io| io&.close }
  end

  def open? = described_class.open?({ described_class::ENV_KEY => @served })

  it "is open while the client waits for its answer" do
    expect(open?).to be(true)
  end

  it "is not once the client hung up" do
    @client.close
    @served.wait_readable(1)
    expect(open?).to be(false)
  end

  it "is not after a reset" do
    @client.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
    @client.close
    @served.wait_readable(1)
    expect(open?).to be(false)
  end

  it "is not when it can't be told: bytes unread, our side closed, no socket" do
    @client.write("x")
    @served.wait_readable(1)
    expect(open?).to be(false)
    @served.close
    expect(open?).to be(false)
    expect(described_class.open?({})).to be(false)
  end

  it "is told from the env WEBrick makes of a request, its body read" do
    @client.write("POST /x HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n{}")
    request = WEBrick::HTTPRequest.new(WEBrick::Config::HTTP)
    request.parse(@served)
    expect(request.body).to eq("{}")
    expect(described_class.open?(request.meta_vars)).to be(true)
    @client.close
    @served.wait_readable(1)
    expect(described_class.open?(request.meta_vars)).to be(false)
  end
end
