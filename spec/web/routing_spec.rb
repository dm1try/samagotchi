# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"

# The route table: which handler every method + path reaches (with which
# captures), what a wrong method or an unknown path gets, and that the Host,
# cross-site and LAN token gates answer before any route.
RSpec.describe Samagotchi::Web::App, "routing" do
  let(:state_dir) { Dir.mktmpdir("web-routing") }
  let(:public_dir) do
    Dir.mktmpdir("web-routing-public").tap do |dir|
      File.write(File.join(dir, "index.html"), "<html>chi</html>")
      File.write(File.join(dir, "app.js"), "// app")
    end
  end
  let(:lan) { nil }
  let(:app) { described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0, lan: lan) }

  let(:handlers) do
    %i[serve_index handle_list handle_create handle_info handle_models handle_events handle_stream
       handle_output handle_cancel handle_stop handle_session_holds handle_stop_holds handle_archive handle_unarchive handle_turn
       handle_question_answer handle_question_dismiss handle_command handle_command_stop handle_running handle_running_stop handle_image_upload handle_image
       handle_show handle_delete handle_context_list handle_peers handle_context_show handle_context_delete handle_render
       handle_resolve handle_summaries handle_wait_prepare handle_wait handle_notes handle_context_add
       handle_context_push handle_verify_fresh handle_peer_message handle_peer_unpair handle_peer_pair handle_peer_say]
  end

  before do
    handlers.each do |name|
      allow(app).to receive(name) do |*args|
        captures = args.reject { |a| a.is_a?(Rack::Request) }
        [299, { "Content-Type" => "application/json" }, [JSON.generate(handler: name.to_s, captures: captures)]]
      end
    end
  end

  after do
    FileUtils.remove_entry(state_dir)
    FileUtils.remove_entry(public_dir)
  end

  def call(path, method: "GET", host: "127.0.0.1:4567", peer: "127.0.0.1", env: {})
    rack_env = Rack::MockRequest.env_for(path, method: method).merge(env)
    rack_env["HTTP_HOST"] = host
    rack_env["REMOTE_ADDR"] = peer
    status, headers, chunks = app.call(rack_env)
    text = +""
    chunks.each { |c| text << c }
    [status, headers, text]
  end

  def routed(path, method: "GET")
    status, _headers, body = call(path, method: method)
    return [status, body] unless status == 299

    parsed = JSON.parse(body)
    [parsed["handler"], *parsed["captures"]]
  end

  it "answers 404 for a session id that isn't one on every /api/sessions/:id route, before any handler" do
    routes = [["GET", "stream"], ["GET", "output"], ["POST", "cancel"], ["POST", "stop"], ["POST", "archive"],
              ["POST", "unarchive"], ["POST", "turn"], ["POST", "answer"], ["POST", "question/dismiss"],
              ["POST", "command"], ["POST", "images"], ["GET", "images/abc.png"], ["GET", nil], ["DELETE", nil],
              ["GET", "context"], ["GET", "peers"], ["GET", "context/pr-1"], ["DELETE", "context/pr-1"], ["POST", "wait/prepare"],
              ["POST", "wait"], ["POST", "notes"], ["POST", "context"], ["POST", "context/pr-1/push"],
              ["GET", "peers/claude/messages/1"], ["DELETE", "peers/claude"], ["POST", "peers/claude/pair"], ["POST", "peers/claude/say"]]
    ["..", "..%2Fx", "%2Ftmp", "a%00b", "a%2Fb", "x.json"].each do |id|
      routes.each do |method, tail|
        path = ["/api/sessions/#{id}", tail].compact.join("/")
        status, body = routed(path, method: method)
        expect(status).to eq(404), "#{method} #{path}"
        expect(JSON.parse(body)["error"]).to eq("not_found")
      end
    end
    expect(routed("/api/sessions/#{"a" * 8}-1234", method: "DELETE")).to eq(["handle_delete", "#{"a" * 8}-1234"])
  end

  it "sends every route to its handler with the path's captures" do
    table = {
      ["GET", "/"] => ["serve_index"],
      ["GET", "/index.html"] => ["serve_index"],
      ["GET", "/api/sessions"] => ["handle_list"],
      ["POST", "/api/sessions"] => ["handle_create"],
      ["GET", "/api/sessions/resolve"] => ["handle_resolve"],
      ["GET", "/api/sessions/summaries"] => ["handle_summaries"],
      ["GET", "/api/info"] => ["handle_info"],
      ["GET", "/api/models"] => ["handle_models"],
      ["GET", "/api/events"] => ["handle_events"],
      ["POST", "/api/render"] => ["handle_render"],
      ["GET", "/api/sessions/s1/stream"] => %w[handle_stream s1],
      ["GET", "/api/sessions/s1/output"] => %w[handle_output s1],
      ["POST", "/api/sessions/s1/cancel"] => %w[handle_cancel s1],
      ["POST", "/api/sessions/s1/stop"] => %w[handle_stop s1],
      ["GET", "/api/sessions/s1/holds"] => %w[handle_session_holds s1],
      ["POST", "/api/sessions/s1/holds/stop"] => %w[handle_stop_holds s1],
      ["POST", "/api/sessions/s1/archive"] => %w[handle_archive s1],
      ["POST", "/api/sessions/s1/unarchive"] => %w[handle_unarchive s1],
      ["POST", "/api/sessions/s1/turn"] => %w[handle_turn s1],
      ["POST", "/api/sessions/s1/wait/prepare"] => %w[handle_wait_prepare s1],
      ["POST", "/api/sessions/s1/wait"] => %w[handle_wait s1],
      ["POST", "/api/sessions/s1/verdicts/c1/fresh"] => %w[handle_verify_fresh s1 c1],
      ["POST", "/api/sessions/s1/notes"] => %w[handle_notes s1],
      ["POST", "/api/sessions/s1/context"] => %w[handle_context_add s1],
      ["POST", "/api/sessions/s1/context/pr-1/push"] => %w[handle_context_push s1 pr-1],
      ["POST", "/api/sessions/s1/answer"] => %w[handle_question_answer s1],
      ["POST", "/api/sessions/s1/question/dismiss"] => %w[handle_question_dismiss s1],
      ["POST", "/api/sessions/s1/command"] => %w[handle_command s1],
      ["POST", "/api/sessions/s1/command/stop"] => %w[handle_command_stop s1],
      ["GET", "/api/sessions/s1/running"] => %w[handle_running s1],
      ["POST", "/api/sessions/s1/running/stop"] => %w[handle_running_stop s1],
      ["POST", "/api/sessions/s1/images"] => %w[handle_image_upload s1],
      ["GET", "/api/sessions/s1/images/abc.png"] => ["handle_image", "s1", "abc.png"],
      ["GET", "/api/sessions/s1/context"] => %w[handle_context_list s1],
      ["GET", "/api/sessions/s1/peers"] => %w[handle_peers s1],
      ["GET", "/api/sessions/s1/peers/claude/messages/3"] => %w[handle_peer_message s1 claude 3],
      ["DELETE", "/api/sessions/s1/peers/claude"] => %w[handle_peer_unpair s1 claude],
      ["POST", "/api/sessions/s1/peers/claude/pair"] => %w[handle_peer_pair s1 claude],
      ["POST", "/api/sessions/s1/peers/claude/say"] => %w[handle_peer_say s1 claude],
      ["GET", "/api/sessions/s1/context/pr-1"] => %w[handle_context_show s1 pr-1],
      ["DELETE", "/api/sessions/s1/context/pr-1"] => %w[handle_context_delete s1 pr-1],
      ["GET", "/api/sessions/s1"] => %w[handle_show s1],
      ["DELETE", "/api/sessions/s1"] => %w[handle_delete s1]
    }
    table.each do |(method, path), expected|
      expect(routed(path, method: method)).to eq(expected), "#{method} #{path}"
    end
  end

  it "answers a wrong method on a known path with the not-found JSON" do
    [
      ["POST", "/"], ["PUT", "/api/sessions"], ["DELETE", "/api/info"], ["POST", "/api/events"], ["GET", "/api/render"],
      ["GET", "/api/sessions/s1/turn"], ["POST", "/api/sessions/s1/stream"], ["GET", "/api/sessions/s1/archive"],
      ["GET", "/api/sessions/s1/question/dismiss"], ["POST", "/api/sessions/s1"], ["PUT", "/api/sessions/s1"],
      ["DELETE", "/api/sessions/s1/images/abc.png"], ["POST", "/api/sessions/resolve"], ["GET", "/api/sessions/s1/wait"],
      ["GET", "/api/sessions/s1/notes"], ["GET", "/api/sessions/s1/context/pr-1/push"]
    ].each do |method, path|
      status, headers, body = call(path, method: method)
      expect([status, headers["Content-Type"], JSON.parse(body)])
        .to eq([404, "application/json; charset=utf-8", { "error" => "not_found", "detail" => "not found: #{path}", "reason" => "no_route" }]),
            "#{method} #{path}"
    end
  end

  it "answers an unknown path with the not-found JSON" do
    ["/nope", "/api/nope", "/api/sessions/s1/nope", "/api/sessions/s1/images/a/b", "/api/sessions/"].each do |path|
      status, _headers, body = call(path)
      expect([status, JSON.parse(body)]).to eq([404, { "error" => "not_found", "detail" => "not found: #{path}", "reason" => "no_route" }]), path
    end
  end

  it "serves public files at the root, under /assets/ and /public/, for any method" do
    ["/app.js", "/assets/app.js", "/public/app.js"].each do |path|
      status, _headers, body = call(path)
      expect([status, body]).to eq([200, "// app"]), path
    end
    expect(call("/app.js", method: "POST")[0]).to eq(200)
    expect(call("/assets/nope.js")[0]).to eq(404)
  end

  it "checks the Host before the cross-site gate, and both before any route" do
    status, _headers, body = call("/api/sessions", host: "evil.example")
    expect([status, JSON.parse(body)["error"]]).to eq([403, "forbidden"])
    status, _headers, body = call("/api/nope", host: "evil.example", env: { "HTTP_ORIGIN" => "https://evil.example" })
    expect([status, JSON.parse(body)["error"]]).to eq([403, "forbidden"])

    status, _headers, body = call("/api/nope", env: { "HTTP_SEC_FETCH_SITE" => "cross-site" })
    expect([status, JSON.parse(body)["error"]]).to eq([403, "cross_origin"])
    status, _headers, body = call("/api/sessions/s1/turn", method: "POST", env: { "HTTP_ORIGIN" => "https://evil.example" })
    expect([status, JSON.parse(body)["error"]]).to eq([403, "cross_origin"])
  end

  context "in LAN mode" do
    let(:lan) { { ip: "192.168.1.55", token: "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" } }

    it "asks a LAN peer and this machine for the token before any route, after the Host and cross-site gates" do
      phone = { host: "192.168.1.55:4567", peer: "192.168.1.20" }
      status, _headers, body = call("/api/sessions/s1", **phone)
      expect([status, JSON.parse(body)["error"]]).to eq([401, "unauthorized"])
      expect(call("/api/nope", **phone)[0]).to eq(401)
      expect(call("/app.js", **phone)[0]).to eq(401)
      expect(call("/api/sessions", host: "evil.example", peer: "192.168.1.20")[0]).to eq(403)
      expect(JSON.parse(call("/api/sessions", **phone, env: { "HTTP_SEC_FETCH_SITE" => "cross-site" })[2])["error"])
        .to eq("cross_origin")

      authed = { "HTTP_AUTHORIZATION" => "Bearer #{lan[:token]}" }
      expect(JSON.parse(call("/api/sessions/s1", **phone, env: authed)[2])["handler"]).to eq("handle_show")
      # This machine's loopback: the token too.
      expect(call("/api/sessions/s1")[0]).to eq(401)
      expect(JSON.parse(call("/api/sessions/s1", env: authed)[2])["handler"]).to eq("handle_show")
    end
  end

  it "answers a handler's exception with a 500 JSON" do
    allow(app).to receive(:handle_info).and_raise(RuntimeError, "boom")
    status, _headers, body = call("/api/info")
    expect([status, JSON.parse(body)]).to eq([500, { "error" => "internal_error", "detail" => "boom" }])
  end

  it "answers an ArgumentError with a 404 on a :session route only, a 500 elsewhere" do
    allow(app).to receive(:handle_stop).and_raise(Samagotchi::Session::NotFound.new("x"))
    status, _headers, body = call("/api/sessions/#{"a" * 8}-1234/stop", method: "POST")
    expect([status, JSON.parse(body)]).to eq([404, { "error" => "not_found", "detail" => "no session x" }])

    allow(app).to receive(:handle_question_answer).and_raise(ArgumentError, "a bug")
    status, _headers, body = call("/api/sessions/#{"a" * 8}-1234/answer", method: "POST")
    expect([status, JSON.parse(body)]).to eq([500, { "error" => "internal_error", "detail" => "a bug" }])
  end
end
