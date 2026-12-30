# frozen_string_literal: true

require "spec_helper"
require "openssl"
require "socket"
require "tempfile"
require "samagotchi/remotes"
require "samagotchi/session_access/http_transport"

RSpec.describe Samagotchi::SessionAccess::HTTPTransport do
  let(:entry) { Samagotchi::Remotes::Entry.new(name: "studio", url: "http://192.168.1.29:4567", token: "tok") }
  let(:transport) { described_class.new(entry) }

  it "sends the token as Bearer, a body as JSON and the query encoded, and reads the answer" do
    stub = stub_request(:post, "http://192.168.1.29:4567/api/sessions/s1/wait?a=b%20c")
           .with(headers: { "Authorization" => "Bearer tok", "Content-Type" => "application/json" }, body: { timeout: 30 }.to_json)
           .to_return(status: 200, body: '{"status":"done"}')

    reply = transport.call(:post, "/api/sessions/s1/wait", query: { a: "b c", none: nil }, body: { timeout: 30 })

    expect(stub).to have_been_requested
    expect(reply).to have_attributes(status: 200, json: { "status" => "done" })
  end

  it "sends raw bytes with their type, and no Authorization without a token" do
    bare = described_class.new(entry.with(token: nil))
    stub = stub_request(:post, "http://192.168.1.29:4567/api/sessions/s1/images?name=a.png")
           .with { |request| request.body == "PNG" && request.headers["Content-Type"] == "image/png" && !request.headers.key?("Authorization") }
           .to_return(status: 201, body: "not json")

    expect(bare.call(:post, "/api/sessions/s1/images", query: { name: "a.png" }, raw: "PNG", content_type: "image/png"))
      .to have_attributes(status: 201, json: nil)
    expect(stub).to have_been_requested
  end

  it "names the remote and why it couldn't be asked" do
    {
      Errno::ECONNREFUSED => "connection refused", Net::OpenTimeout => "no answer within 5 s",
      Net::ReadTimeout => "it took the request but sent no answer within 75 s", Errno::EHOSTUNREACH => "host unreachable",
      SocketError.new("getaddrinfo: nodename nor servname provided") => "can't find host 192.168.1.29",
      Errno::ECONNRESET => "the connection broke (ECONNRESET)",
      Net::HTTPBadResponse.new("wrong status line: \"SSH-2.0-OpenSSH_9.6\"") => "it didn't answer HTTP (is it chi web's port?)",
      Net::HTTPHeaderSyntaxError.new("wrong header line format") => "it didn't answer HTTP (is it chi web's port?)",
      Net::WriteTimeout => "it took no request within 75 s",
      Timeout::Error => "no answer in time"
    }.each do |error, words|
      stub_request(:get, "http://192.168.1.29:4567/api/info").to_raise(error)
      expect { transport.call(:get, "/api/info") }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, "remote studio (http://192.168.1.29:4567): #{words}")
    end
  end

  it "tells a request that went out unanswered from one that never went" do
    unanswered = Samagotchi::SessionAccess::RemoteUnanswered
    { Net::ReadTimeout => true, Errno::ECONNRESET => true, EOFError => true, Errno::ECONNREFUSED => false, Net::OpenTimeout => false,
      Errno::ETIMEDOUT => true, Net::WriteTimeout => false, Net::HTTPBadResponse => true, Net::HTTPHeaderSyntaxError => true,
      Timeout::Error => true, OpenSSL::SSL::SSLError.new("unexpected eof while reading") => true }
      .each do |error, went|
        stub_request(:post, "http://192.168.1.29:4567/api/sessions/s1/turn").to_raise(error)
        expect { transport.call(:post, "/api/sessions/s1/turn", body: {}) }
          .to raise_error(Samagotchi::SessionAccess::RemoteFailed) { |raised| expect(raised.is_a?(unanswered)).to be(went), error.inspect }
      end
  end

  # Real sockets: WebMock has no connect or handshake to fail.
  describe "over a real connection" do
    let(:key) { OpenSSL::PKey::RSA.new(2048) }
    let(:cert) do
      OpenSSL::X509::Certificate.new.tap do |made|
        made.version = 2
        made.serial = 1
        made.subject = made.issuer = OpenSSL::X509::Name.parse("/CN=127.0.0.1")
        made.public_key = key.public_key
        made.not_before = Time.now - 60
        made.not_after = Time.now + 600
        made.add_extension(OpenSSL::X509::ExtensionFactory.new(made, made).create_extension("subjectAltName", "IP:127.0.0.1"))
        made.sign(key, OpenSSL::Digest.new("SHA256"))
      end
    end

    # WebMock connects inside the request unless told to do it at #start.
    before { WebMock.allow_net_connect!(net_http_connect_on_start: true) }
    after { WebMock.disable_net_connect! }

    # A TLS server that reads the request and drops the TCP connection, with
    # no TLS goodbye.
    def dropped_after_request
      tcp = TCPServer.new("127.0.0.1", 0)
      context = OpenSSL::SSL::SSLContext.new
      context.cert = cert
      context.key = key
      seen = []
      server = Thread.new do
        socket = tcp.accept
        tls = OpenSSL::SSL::SSLSocket.new(socket, context).accept
        # All of it: a close with bytes unread is a reset, not an EOF.
        seen << +""
        seen.first << tls.readpartial(4096) until seen.first.end_with?('{"prompt":"hi"}')
      rescue OpenSSL::SSL::SSLError, SystemCallError
        nil # the client refused the certificate
      ensure
        socket&.close
      end
      here = described_class.new(entry.with(url: "https://127.0.0.1:#{tcp.addr[1]}"))
      error = begin
        here.call(:post, "/api/sessions/s1/turn", body: { prompt: "hi" })
      rescue Samagotchi::SessionAccess::RemoteFailed => e
        e
      end
      [error, seen]
    ensure
      join!(server, "the TLS server")
      tcp.close
    end

    it "says a TLS connection dropped after the request went unanswered; a failed handshake never went" do
      refused, seen = dropped_after_request
      expect(refused).to be_an_instance_of(Samagotchi::SessionAccess::RemoteFailed)
      expect(refused.message).to include("TLS failed", "certificate verify failed")
      expect(seen).to be_empty

      Tempfile.create("ca") do |ca|
        ca.write(cert.to_pem)
        ca.flush
        allow(Net::HTTP).to(receive(:new).and_wrap_original { |new, *args| new.call(*args).tap { |http| http.ca_file = ca.path } })
        dropped, seen = dropped_after_request
        expect(dropped).to be_an_instance_of(Samagotchi::SessionAccess::RemoteUnanswered)
        expect(seen.first).to start_with("POST /api/sessions/s1/turn").and match(/^Connection: close\r$/i)
        expect(dropped.message).to match(/TLS failed: .*unexpected eof/)
      end
    end

    it "keeps a connect that timed out as never sent" do
      http = instance_double(Net::HTTP, "use_ssl=": nil, "open_timeout=": nil, "read_timeout=": nil, "write_timeout=": nil,
                                        "max_retries=": nil)
      allow(http).to receive(:start).and_raise(Errno::ETIMEDOUT)
      allow(Net::HTTP).to receive(:new).and_return(http)

      expect { transport.call(:post, "/api/sessions/s1/turn", body: {}) }
        .to raise_error(an_instance_of(Samagotchi::SessionAccess::RemoteFailed)) { |e| expect(e.message).to end_with("no answer within 5 s") }
    end
  end

  it "takes a request's own read timeout, and names it when it passes" do
    http = instance_double(Net::HTTP, "use_ssl=": nil, "open_timeout=": nil, "max_retries=": nil)
    allow(http).to receive(:start).and_yield(http)
    allow(http).to receive(:read_timeout=)
    allow(http).to receive(:write_timeout=)
    allow(http).to receive(:request).and_raise(Net::ReadTimeout)
    allow(Net::HTTP).to receive(:new).and_return(http)

    expect { transport.call(:post, "/api/sessions/s1/turn", body: {}, read_timeout: 45) }
      .to raise_error(Samagotchi::SessionAccess::RemoteFailed, /sent no answer within 45 s\z/)
    expect(http).to have_received(:read_timeout=).with(45)
  end

  it "connects to an IPv6 remote's bare address (Net::HTTP brackets its Host)" do
    http = instance_double(Net::HTTP, "use_ssl=": nil, "open_timeout=": nil, "max_retries=": nil, "read_timeout=": nil,
                                      "write_timeout=": nil, request: instance_double(Net::HTTPOK, code: "200", body: "{}"))
    allow(http).to receive(:start).and_yield(http)
    allow(Net::HTTP).to receive(:new).and_return(http)

    described_class.new(entry.with(url: "http://[fe80::1]:4567")).call(:get, "/api/info")
    expect(Net::HTTP).to have_received(:new).with("fe80::1", 4567)
  end

  it "never shows the token in inspect" do
    expect(transport.inspect).not_to include("tok\"")
    expect(transport.inspect).to include("remote studio")
  end
end
