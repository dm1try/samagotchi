# frozen_string_literal: true

require "spec_helper"
require "json"
require "net/http"
require "rack/mock"
require "tmpdir"
require "zlib"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/remotes"
require "samagotchi/session_access/http_transport"
require "samagotchi/web/app"
require_relative "../support/web_server"

# chi web's answers, gzipped for a client that takes it (Web::Compression).
RSpec.describe Samagotchi::Web::Compression do
  let(:root) { Dir.mktmpdir("web-compression") }
  let(:state_dir) { File.join(root, "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:app) { Samagotchi::Web::App.new(state_dir: state_dir, bridge_wait_timeout: 0) }
  let(:words) { "a long answer with an é, " * 400 }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      s.messages = [{ role: "user", content: "go" }, { role: "model", content: words }]
      s.save(state_dir: state_dir)
    end
  end

  after { FileUtils.remove_entry(root) }

  def get(path, accept = nil, method: "GET", **env)
    given = { "HTTP_HOST" => "127.0.0.1", "HTTP_ACCEPT_ENCODING" => accept, method: method, **env }.compact
    app.call(Rack::MockRequest.env_for(path, given))
  end

  it "sends a session, the page and its files gzipped when asked, and the same bytes as ever when not" do
    ["/api/sessions/#{session.id}", "/", "/assets/app.js"].each do |path|
      status, headers, body = get(path)
      expect([status, headers["Content-Encoding"], headers["Vary"]]).to eq([200, nil, "Accept-Encoding"]), path
      expect(headers["Content-Length"].to_i).to eq(body.first.bytesize)

      _status, zipped_headers, zipped = get(path, "gzip, deflate, br")
      expect(zipped_headers.values_at("Content-Encoding", "Vary")).to eq(%w[gzip Accept-Encoding]), path
      expect(zipped_headers["Content-Length"].to_i).to eq(zipped.first.bytesize)
      expect(zipped.first.bytesize).to be < body.first.bytesize / 2
      expect(Zlib.gunzip(zipped.first).b).to eq(body.first.b)
      expect(zipped_headers.except("Content-Encoding", "Content-Length")).to eq(headers.except("Content-Length"))
    end
  end

  it "answers a gzipped file's ETag with a bodyless 304, and HEAD with the length GET has" do
    _status, headers, body = get("/assets/app.js", "gzip")
    status, again, empty = get("/assets/app.js", "gzip", "HTTP_IF_NONE_MATCH" => headers["ETag"])
    expect([status, empty, again["ETag"], again["Vary"], again["Content-Encoding"]]).to eq([304, [], headers["ETag"], "Accept-Encoding", nil])
    expect(get("/assets/app.js", nil, "HTTP_IF_NONE_MATCH" => headers["ETag"])[0]).to eq(304)

    _status, head, = get("/assets/app.js", "gzip", method: "HEAD")
    expect(head["Content-Length"].to_i).to eq(body.first.bytesize)
  end

  it "reads Accept-Encoding: gzip by name or by *, not with q=0" do
    { "gzip" => true, "br, GZIP;q=0.5" => true, "*" => true, "gzip;q=1.0,deflate;q=0.6,identity;q=0.3" => true,
      "gzip;q=0" => false, "gzip; q=0.000, *" => false, "*;q=0" => false, "br" => false, "" => false, nil => false }.each do |header, taken|
      expect(described_class.accepted?(header)).to be(taken), header.inspect
    end
  end

  it "leaves alone a stream, an image, an encoded, a small, a failed and a POST's answer" do
    text = ["x" * 5000]
    json = { "Content-Type" => "application/json; charset=utf-8" }
    env = { "REQUEST_METHOD" => "GET", "HTTP_ACCEPT_ENCODING" => "gzip" }
    [
      [200, { "Content-Type" => "text/event-stream" }, text],
      [200, json.merge("rack.hijack" => ->(_io) {}), []],
      [200, json, text.each],
      [200, { "Content-Type" => "image/png" }, text],
      [200, { "Content-Type" => "image/svg+xml" }, text],
      [200, json.merge("Content-Encoding" => "br"), text],
      [200, json, ["x" * 4095]],
      [500, json, text]
    ].each { |response| expect(described_class.call(env, response)).to equal(response), response[1].inspect }

    response = [200, json, text]
    expect(described_class.call(env.merge("REQUEST_METHOD" => "POST"), response)).to equal(response)
    expect(described_class.call(env, response)[1]["Content-Encoding"]).to eq("gzip")
  end

  it "leaves a session alone while someone is invited to it" do
    grants = Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir))
    issued = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir)
    path = "/api/sessions/#{session.id}"
    expect(get(path, "gzip")[1].keys).not_to include("Content-Encoding", "Vary")
    expect(JSON.parse(get(path, "gzip")[2].first)["messages"].last["content"]).to include("a long answer")

    Samagotchi::Participants.write(session.id, [issued.grant.with(revoked_at: Time.now.utc.iso8601)], state_dir: state_dir)
    expect(get(path, "gzip")[1]["Content-Encoding"]).to eq("gzip")
  end

  context "when served for real" do
    around do |example|
      WebMock.allow_net_connect! if defined?(WebMock)
      example.run
    ensure
      WebMock.disable_net_connect! if defined?(WebMock)
    end

    before { @web = WebServer.start(app) }
    after { @web.stop }

    def raw(path, method: Net::HTTP::Get, **headers)
      request = method.new(path, { "Accept-Encoding" => "identity", "Connection" => "close" }.merge(headers.transform_keys(&:to_s)))
      Net::HTTP.start("127.0.0.1", @web.port) { |http| http.request(request) }
    end

    it "gives a remote's transport, whose Net::HTTP asks for gzip by itself, the very answer a plain client gets" do
      path = "/api/sessions/#{session.id}"
      plain = raw(path)
      expect([plain["Content-Encoding"], plain["Content-Length"].to_i]).to eq([nil, plain.body.bytesize])
      expect(raw(path, "Accept-Encoding": "gzip").body.b).to start_with("\x1F\x8B".b)

      sent = []
      allow(described_class).to(receive(:call).and_wrap_original { |original, *args| original.call(*args).tap { |r| sent << r[1]["Content-Encoding"] } })
      entry = Samagotchi::Remotes::Entry.new(name: "box", url: @web.url, token: nil)
      reply = Samagotchi::SessionAccess::HTTPTransport.new(entry).call(:get, path)
      expect(sent).to eq(["gzip"])
      expect([reply.status, reply.body.b]).to eq([200, plain.body.b])
      expect(reply.json.dig("messages", -1, "content")).to include(words.strip)
    end

    it "sends HEAD the headers alone" do
      get_length = raw("/assets/app.js", "Accept-Encoding": "gzip")["Content-Length"]
      head = raw("/assets/app.js", method: Net::HTTP::Head, "Accept-Encoding": "gzip")
      expect([head.code, head["Content-Encoding"], head["Content-Length"], head.body]).to eq(["200", "gzip", get_length, nil])
    end
  end
end
