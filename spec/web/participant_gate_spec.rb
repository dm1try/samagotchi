# frozen_string_literal: true

require "spec_helper"
require "support/outdated_grants"
require "tmpdir"
require "json"
require "rack/mock"
require "socket"

require "samagotchi/web/app"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/archive_store"
require "samagotchi/forwarded_turn"

# chi web's gate for a participant's token (a Grants grant): who they
# are, the three routes they reach, and every refusal that is theirs.
RSpec.describe Samagotchi::Web::App, "participant gate" do
  include OutdatedGrants

  let(:owner_token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:lan_ip) { "192.168.1.55" }
  let(:phone) { "192.168.1.20" }
  let(:root) { Dir.mktmpdir("web-participant") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:public_dir) do
    Dir.mktmpdir("web-participant-public").tap do |dir|
      File.write(File.join(dir, "index.html"), "<html><body>main page</body></html>")
    end
  end
  let(:now) { [Time.now] }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir), clock: -> { now.first }) }
  let(:app) do
    described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0, grants: grants,
                        lan: { ip: lan_ip, token: owner_token })
  end
  let(:session) { new_session("plan review") }
  let(:other) { new_session("secret work") }
  let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir) }
  let(:token) { issued.token }

  def new_session(title)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |session|
      session.title = title
      session.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))
    end
  end

  after do
    FileUtils.remove_entry(root)
    FileUtils.remove_entry(public_dir)
  end

  def call(path, method: "GET", peer: phone, bearer: token, headers: {})
    env = Rack::MockRequest.env_for(path, method: method, **headers)
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = peer
    env["HTTP_AUTHORIZATION"] = "Bearer #{bearer}" if bearer
    status, headers, chunks = app.call(env)
    text = +""
    chunks.each { |chunk| text << chunk }
    [status, headers, text]
  end

  def json(path, **) = call(path, **).then { |status, _h, body| [status, JSON.parse(body)] }

  def audit = File.readlines(File.join(Samagotchi::Session.session_dir(session.id, state_dir: state_dir),
                                       Samagotchi::Participants::LOG)).map { |line| JSON.parse(line) }

  it "does not grant participants the owner's peer exchange route" do
    expect(json("/api/sessions/#{session.id}/peers")).to eq(
      [403, { "error" => "not_permitted", "detail" => Samagotchi::ParticipantMessages::NOT_PERMITTED }]
    )
  end

  it "does not grant participants the peer mailbox's routes" do
    refused = [403, { "error" => "not_permitted", "detail" => Samagotchi::ParticipantMessages::NOT_PERMITTED }]
    expect(json("/api/sessions/#{session.id}/peers/claude/messages/1")).to eq(refused)
    expect(json("/api/sessions/#{session.id}/peers/claude", method: "DELETE")).to eq(refused)
    expect(json("/api/sessions/#{session.id}/peers/claude/pair", method: "POST")).to eq(refused)
    expect(json("/api/sessions/#{session.id}/peers/claude/say", method: "POST")).to eq(refused)
  end

  describe "who a request is" do
    it "is the owner for the owner's token, whatever grants exist" do
      token
      expect(app.send(:principal_for, Rack::Request.new(Rack::MockRequest.env_for("/", "HTTP_AUTHORIZATION" => "Bearer #{owner_token}",
                                                                                     "REMOTE_ADDR" => phone)))).to be_owner
    end

    it "is a participant for a live grant's token, authoring as p:<id>" do
      req = Rack::Request.new(Rack::MockRequest.env_for("/", "HTTP_AUTHORIZATION" => "Bearer #{token}", "REMOTE_ADDR" => phone))
      principal = app.send(:principal_for, req)
      expect(principal).not_to be_owner
      expect(principal.kind).to eq(:participant)
      expect(principal.author).to eq("p:#{issued.grant.id}")
    end
  end

  describe "a participant's token on this machine (a loopback peer, or chi web not on the LAN)" do
    let(:loopback) { "127.0.0.1" }

    it "is the participant, never the owner: Bearer, cookie and the page's trade" do
      expect(json("/api/info", peer: loopback).last.keys).to contain_exactly("app", "version", "features")
      expect(json("/api/sessions", peer: loopback)).to eq([403, { "error" => "not_permitted",
                                                                  "detail" => Samagotchi::ParticipantMessages::NOT_PERMITTED }])
      cookie = { "HTTP_COOKIE" => "chi_token=#{token}" }
      expect(call("/", peer: loopback, bearer: nil, headers: cookie)[2]).to include(%(data-viewer-kind="participant"))
      status, headers, = call("/?token=#{token}", peer: loopback, bearer: nil)
      expect([status, headers["Location"], headers["Set-Cookie"].to_s[/\Achi_token=[^;]*/]]).to eq([303, "/", "chi_token=#{token}"])

      plain = described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0, grants: grants)
      req = Rack::Request.new(Rack::MockRequest.env_for("/api/info", "HTTP_AUTHORIZATION" => "Bearer #{token}",
                                                                     "REMOTE_ADDR" => phone))
      expect(plain.send(:principal_for, req)&.author).to eq("p:#{issued.grant.id}")
    end

    it "is refused once the grant ended (401); on the LAN the cookie stays, the gate asking this machine too" do
      token
      Samagotchi::Participants.revoke(grants, session_id: session.id, state_dir: state_dir)
      expect(json("/api/info", peer: loopback).last["error"]).to eq("token_revoked")
      status, headers, body = call("/", peer: loopback, bearer: nil, headers: { "HTTP_COOKIE" => "chi_token=#{token}" })
      expect([status, headers["Set-Cookie"]]).to eq([401, nil])
      expect(body).to include("revoked")
      expect(call("/", peer: loopback, bearer: nil).first).to eq(401)
    end

    it "is cleared once the grant ended on a chi web not on the LAN, so the owner's browser is the owner again" do
      token
      Samagotchi::Participants.revoke(grants, session_id: session.id, state_dir: state_dir)
      plain = described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0, grants: grants)
      env = Rack::MockRequest.env_for("/", "HTTP_COOKIE" => "chi_token=#{token}", "HTTP_HOST" => "127.0.0.1:4567",
                                           "REMOTE_ADDR" => loopback)
      status, headers, = plain.call(env)
      expect([status, headers["Set-Cookie"].to_s]).to match([401, a_string_starting_with("chi_token=; ")])
      env = Rack::MockRequest.env_for("/", "HTTP_HOST" => "127.0.0.1:4567", "REMOTE_ADDR" => loopback)
      expect(plain.call(env).last.each.to_a.join).to include(%(data-viewer-kind="owner"))
    end

    it "is the owner with the owner's token, whatever cookie a participant link left; with no token at all, nobody" do
      cookie = { "HTTP_COOKIE" => "chi_token=#{token}" }
      expect(json("/api/info", peer: loopback, bearer: owner_token, headers: cookie).last.keys).to include("pid", "cwd")
      expect(json("/api/sessions", peer: loopback, bearer: nil).map { |part| part.is_a?(Hash) ? part["error"] : part })
        .to eq([401, "unauthorized"])
      # chi's token-less probe: its checked fields only (ProxyGate#probe_info).
      expect(json("/api/info", peer: loopback, bearer: nil).last.keys).not_to include("cwd")
    end
  end

  describe "the routes a participant reaches" do
    it "GET /api/sessions/:id: the main page's show, filtered (participant_show_spec); brief: title, status and participants" do
      status, body = json("/api/sessions/#{session.id}?brief=1")
      expect(status).to eq(200)
      expect(body).to eq("session" => { "id" => session.id, "title" => "plan review", "status" => session.status,
                                        "participants" => [{ "id" => issued.grant.id, "name" => "Alex",
                                                             "role" => "participant" }] })
      status, show = json("/api/sessions/#{session.id}")
      expect(status).to eq(200)
      expect(show.dig("session", "title")).to eq("plan review")
      expect(show.dig("viewer", "kind")).to eq("participant")
      %w[cards=1 tail=1 timing=1].each { |query| expect(json("/api/sessions/#{session.id}?#{query}").first).to eq(200), query }
      # Nothing of the owner's chi web, such as the Markdown tip.
      [show, json("/api/sessions/#{session.id}?tail=1").last].each do |read|
        expect(read.values_at("markdown_tip", "markdown_warning")).to eq([nil, nil])
      end
    end

    it "GET /api/info: app, version and features, not this machine's pid, cwd or LAN address" do
      status, body = json("/api/info")
      expect(status).to eq(200)
      expect(body.keys).to contain_exactly("app", "version", "features")
      expect(body["features"]).to include(Samagotchi::Web::SessionAccessRoutes::FEATURE)
    end

    it "GET /: the main page, stamped with their viewer and their grant's session, nothing of the owner's machine" do
      status, headers, body = call("/")
      expect(status).to eq(200)
      expect(headers["Content-Type"]).to start_with("text/html")
      expect(body).to include("main page", %(data-viewer-kind="participant"), %(data-session="#{session.id}"),
                              %(data-session-title="plan review"))
      expect(body).not_to include("data-home", "data-sessions-dir", "data-server-dir", "data-project-", "data-start-commands", "data-core-commands")
      expect(call("/?as=owner")[2]).to include(%(data-viewer-kind="participant"))
      # The owner's "view as a participant" is gone: the owner's page.
      expect(call("/?as=participant", bearer: owner_token)[2]).to include(%(data-viewer-kind="owner"))
    end

    it "GET /: the main page carries the Annotate presets for a participant too" do
      expect(call("/")[2]).to include(%(data-annotate-presets="Agreed|Could you please elaborate?"))
    end

    it "never shows an untitled session's first prompt as its title (Session#display_title's fallback)" do
      session.title = nil
      session.messages << { role: "user", content: "the secret plan for the launch" }
      session.compute_first_preview!
      session.save(state_dir: state_dir)
      expect(session.display_title).to include("secret plan")

      expect(json("/api/sessions/#{session.id}").last.dig("session", "title")).to eq("an untitled session")
      expect(call("/")[2]).not_to include("secret plan")
    end

    it "escapes what the page shows" do
      session.title = "<b>Kim</b>"
      session.save(state_dir: state_dir)
      body = call("/")[2]
      expect(body).to include(%(data-session-title="&lt;b&gt;Kim&lt;/b&gt;"))
      expect(body).not_to include("<b>Kim</b>")
    end

    it "keeps a backslash-ampersand in a title as it is, never a backreference into the page" do
      session.title = 'Al\&ex'
      session.save(state_dir: state_dir)
      body = call("/")[2]
      expect(body).to include(%(data-session-title="Al\\&amp;ex"))
      expect(body.scan("<body").size).to eq(1)
    end

    it "trades ?token= for the cookie holding the participant's token, and the cookie lets them in" do
      status, headers, = call("/?token=#{token}&x=1", bearer: nil)
      expect(status).to eq(303)
      expect(headers["Location"]).to eq("/?x=1")
      expect(headers["Set-Cookie"]).to start_with("chi_token=#{token};")
      expect(call("/", bearer: nil, headers: { "HTTP_COOKIE" => "chi_token=#{token}" })[2]).to include(%(data-viewer-kind="participant"))
    end
  end

  describe "what a participant is refused" do
    # A concrete path for a route's pattern: its first capture the
    # participant's session, any other "x".
    def path_for(pattern, id)
      first = true
      source = pattern.source.delete_prefix("\\A").delete_suffix("\\z").gsub("(?:index\\.html)?", "").gsub("\\.", ".")
      source.gsub("([^/]+)") { first ? (first = false) || id : "x" }
    end

    it "gets 403 not_permitted on every route their role doesn't reach, worded for a participant (generated from ROUTES)" do
      participant = Samagotchi::Web::Principal.new(kind: :participant, grant: issued.grant)
      rows = described_class.const_get(:ROUTES).reject { |row| participant.permits?(row[3]) }
      expect(rows.size).to be >= 40
      expect(rows.map { |row| row[2] }).to include(:handle_running, :handle_running_stop)
      rows.each do |verb, pattern, handler|
        path = path_for(pattern, session.id)
        expect(pattern).to match(path), "#{handler}: #{path} isn't its own route"
        status, body = json(path, method: verb)
        expect([status, body["error"]]).to eq([403, "not_permitted"]), "#{verb} #{path} (#{handler})"
        expect(body["detail"]).to eq("a participant can't do that: only the session's owner can")
      end
    end

    # Pages are the owner's alone (Web::PageRoutes, docs/internals/pages.md).
    it "refuses a participant every page route that the owner's token answers" do
      calls = [["GET", "/api/pages"], ["GET", "/api/pages/usage"], ["POST", "/api/pages/usage/run"],
               ["DELETE", "/api/pages/usage"]]
      calls.each do |verb, path|
        status, body = json(path, method: verb)
        expect([status, body["error"]]).to eq([403, "not_permitted"]), "#{verb} #{path}"
      end
      with_env("XDG_CONFIG_HOME" => File.join(root, "config"), "XDG_STATE_HOME" => File.join(root, "state")) do
        expect(json("/api/pages", bearer: owner_token)).to eq([200, { "pages" => [] }])
        expect(json("/api/pages/usage", bearer: owner_token).first).to eq(404)
      end
    end

    it "gets 404 for POST /api/sessions/last/ask (another session's address): nothing sent or recorded" do
      expect(Samagotchi::SessionManager).not_to receive(:deliver_turn)
      status, body = json("/api/sessions/last/ask", method: "POST", headers: { input: JSON.generate(prompt: "hi") })
      expect([status, body["error"]]).to eq([404, "not_found"])
      expect(File).not_to exist(Samagotchi::Web::LastAsk.path(state_dir: state_dir))
    end

    it "neither reads nor changes what the owner heard last: every road there is refused" do
      last_ask = Samagotchi::Web::LastAsk
      last_ask.record(session.id, state_dir: state_dir)
      last_ask.hear(session.id, "q-heard", state_dir: state_dir)
      kept = File.read(last_ask.path(state_dir: state_dir))
      session.pending_question = { id: "q-heard", question: "Gross or net prices?", options: %w[gross net] }
      session.save(state_dir: state_dir)
      target = Samagotchi::ReplyWait::Target.new(turn: "t1", report_turn_id: "t1", queued: true)
      held = Samagotchi::SessionAccess::Exchange::Token.dump(session.id, target, reply_for: Samagotchi::ReplyFor.parse("voice"))
      said = { prompt: "net", reply_for: "voice", request_id: "r1" }

      roads = { "last/ask" => said, "#{session.id}/ask" => said, "#{session.id}/wait" => { token: held },
                "#{session.id}/answer" => { id: "q-heard", selected: ["net"], wait: 1, reply_for: "voice" } }
      served, phone_side = UNIXSocket.pair
      roads.each do |road, body|
        status, text = call("/api/sessions/#{road}", method: "POST",
                                                     headers: { input: JSON.generate(body), Samagotchi::Web::ClientSocket::ENV_KEY => served })
                       .values_at(0, 2)
        expect(status).to be_between(400, 404), road
        expect(text).not_to include("q-heard"), road
        expect(text).not_to include("Gross"), road
      end
      expect(File.read(last_ask.path(state_dir: state_dir))).to eq(kept)
    ensure
      [served, phone_side].each { |io| io&.close }
    end

    it "is refused a create that answers its first turn (403), web.ask_dir set or not: no session made" do
      session
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("web.ask_dir").and_return(root)
      before = Dir.glob(File.join(state_dir, "*.json")).sort
      status, body = json("/api/sessions", method: "POST", headers: { input: JSON.generate(prompt: "hi", reply_for: "voice") })
      expect([status, body["error"]]).to eq([403, "not_permitted"])
      expect(Dir.glob(File.join(state_dir, "*.json")).sort).to eq(before)
    end

    it "reaches POST …/turn as a review turn (P3b; spec/web/participant_turn_spec.rb)" do
      expect(json("/api/sessions/#{session.id}/turn", method: "POST").first).to eq(400)
    end

    it "is refused a wait token on POST …/wait (an owner's thin-client wait), even one for their own session" do
      target = Samagotchi::ReplyWait::Target.new(turn: "t1", report_turn_id: "t1", queued: true)
      wait_token = Samagotchi::SessionAccess::Exchange::Token.dump(session.id, target)

      expect(json("/api/sessions/#{session.id}/wait", method: "POST", headers: { input: JSON.generate(token: wait_token) }))
        .to eq([400, { "error" => "invalid_wait", "detail" => "a participant's wait takes a turn, not a token" }])
    end

    it "learns nothing of a session the owner's message was forwarded to: a made-up token, the owner's wait and asks are refused" do
      target = Samagotchi::ReplyWait::Target.new(turn: "s1", report_turn_id: "s1", queued: true)
      voice = Samagotchi::ReplyFor.parse("voice")
      dir = ->(s) { Samagotchi::Session.session_dir(s.id, state_dir: state_dir) }
      Samagotchi::ForwardedTurn.record(dir.call(session), "t1", to: other.id, to_turn: "s1")
      Samagotchi::SessionInbox.write_output(dir.call(session), "Sent on.", enqueued_id: "t1")
      Samagotchi::SessionInbox.write_output(dir.call(other), "the secret answer", enqueued_id: "s1")
      made_up = Samagotchi::SessionAccess::Exchange::Token.dump(other.id, target, reply_for: voice, followed: true)
      own = Samagotchi::SessionAccess::Exchange::Token.dump(session.id, target.with(turn: "t1", report_turn_id: "t1"), reply_for: voice)
      post = ->(path, body) { json(path, method: "POST", headers: { input: JSON.generate(body) }) }

      answers = [post.call("/api/sessions/#{other.id}/wait", { token: made_up }), post.call("/api/sessions/#{session.id}/wait", { token: made_up }),
                 post.call("/api/sessions/#{session.id}/wait", { token: own }), post.call("/api/sessions/#{session.id}/wait", { turn: "t1", timeout: 0.1 }),
                 post.call("/api/sessions/#{session.id}/ask", { prompt: "hi", reply_for: "voice" }), post.call("/api/sessions", { prompt: "hi", reply_for: "voice" }),
                 post.call("/api/sessions/#{session.id}/answer", { id: "q1", selected: ["a"], wait: 1 }), json("/api/sessions/#{session.id}")]
      expect(answers[0..6].map(&:first)).to eq([404, 400, 400, 403, 403, 403, 403])
      # The other session's id only as they gave it themselves, in words any unknown id gets.
      expect(answers.first.last).to eq("error" => "not_found", "detail" => "no session #{other.id}")
      expect(answers.drop(1).to_s).not_to include(other.id, other.id[0, 8], "secret", "forwarded_from")
      # The owner's own wait on the same token follows it.
      expect(json("/api/sessions/#{session.id}/wait", method: "POST", bearer: owner_token, headers: { input: JSON.generate(token: own) }).last)
        .to include("session_id" => other.id, "forwarded_from" => session.id)
    end

    it "reaches GET …/images/<name> as their own uploads only: 404 for one they didn't upload" do
      expect(json("/api/sessions/#{session.id}/images/0123456789abcdef.png").first).to eq(404)
    end

    it "reaches GET …/prompt_history as their own list, an own_prompt_history :session route (spec/web/participant_history_spec.rb)" do
      row = described_class.const_get(:ROUTES).find { |route| route[2] == :handle_prompt_history }
      expect(row.values_at(0, 3, 4)).to eq(["GET", :own_prompt_history, :session])
      expect(json("/api/sessions/#{session.id}/prompt_history")).to eq([200, { "entries" => [] }])
    end

    it "reaches POST …/images as their own upload (spec/web/participant_images_spec.rb)" do
      expect(json("/api/sessions/#{session.id}/images", method: "POST")).to eq([422, { "error" => "bad_image",
                                                                                       "detail" => Samagotchi::ParticipantMessages::BAD_IMAGE }])
    end

    it "cannot flag a System 1 auto-allow through the owner's route" do
      status, body = json("/api/sessions/#{session.id}/guardrails/wrong", method: "POST")

      expect([status, body["error"], body["detail"]]).to eq([
        403, "not_permitted", "a participant can't do that: only the session's owner can"
      ])
    end

    it "gets 404 for another session on any session route, as if it didn't exist" do
      rows = described_class.const_get(:ROUTES).select { |row| row[1].source.include?("/api/sessions/([^/]+)") }
      rows.each do |verb, pattern, handler|
        missing = json(path_for(pattern, "no-such-session"), method: verb)
        existing = json(path_for(pattern, other.id), method: verb)
        expect(existing.first).to eq(404), "#{verb} #{handler}"
        expect(existing.last["error"]).to eq("not_found")
        expect(existing.last["detail"]).to eq(missing.last["detail"].sub("no-such-session", other.id)), handler.to_s
      end
    end

    it "never gets GET …/delete_plan, the owner's session_controls route: 403 for their own session, 404 for another's" do
      row = described_class.const_get(:ROUTES).find { |route| route[2] == :handle_delete_plan }
      expect(row[3..]).to eq(%i[session_controls session])
      own = json("/api/sessions/#{session.id}/delete_plan")
      expect([own.first, own.last["error"]]).to eq([403, "not_permitted"])
      expect(own.last.keys).not_to include("chained", "link", "chain")
      theirs = json("/api/sessions/#{other.id}/delete_plan")
      expect([theirs.first, theirs.last["error"]]).to eq([404, "not_found"])
      expect(theirs.last.keys).not_to include("chained", "link", "chain")
    end

    it "audits a refused route once a minute, with the participant and the reason" do
      3.times { call("/api/sessions") }
      refused = audit.select { |line| line["event"] == "refused" }
      expect(refused.map { |line| line.slice("participant", "method", "path", "reason") })
        .to eq([{ "participant" => issued.grant.id, "method" => "GET", "path" => "/api/sessions", "reason" => "not_permitted" }])
    end

    it "records the first use and each new peer" do
      call("/api/info")
      call("/api/info")
      call("/api/info", peer: "192.168.1.21")
      peers = audit.select { |line| line["event"] == "peer" }.map { |line| line["ip"] }
      expect(peers).to eq([phone, "192.168.1.21"])
      expect(grants.find(issued.grant.id).last_used_at).not_to be_nil
    end
  end

  describe "an ended grant" do
    it "answers 401 token_revoked once revoked, on the API and as a page" do
      token
      Samagotchi::Participants.revoke(grants, session_id: session.id, state_dir: state_dir)
      status, body = json("/api/info")
      expect([status, body["error"], body["detail"]]).to eq([401, "token_revoked", "this link was revoked by the session's owner"])
      status, _h, page = call("/")
      expect(status).to eq(401)
      expect(page).to include("This link was revoked by the session's owner.")
    end

    it "answers 401 token_expired after its expiry (an injected clock), and audits it once" do
      token
      now[0] += Samagotchi::Grants::DEFAULT_TTL
      2.times do
        status, body = json("/api/sessions/#{session.id}")
        expect([status, body["error"], body["detail"]])
          .to eq([401, "token_expired", "this link expired: ask the session's owner for a new one"])
      end
      expect(audit.count { |line| line["event"] == "expired" }).to eq(1)
      expect(call("/")[2]).to include("This link expired: ask the session's owner for a new one.")
    end

    # The owner's call: every link an older chi issued (role reviewer: its
    # pair links of the last release and its read-only ones) stops working,
    # and its holder reads one plain line, not the generic 401 page.
    it "answers 401 token_outdated for an older chi's link, pair or read-only, on the API and as its own page; nothing written" do
      token
      [{ mode: "pair" }, { mode: nil }].each do |older|
        make_outdated!(grants, issued.grant, state_dir: state_dir, **older)
        before = File.binread(grants.path)
        status, body = json("/api/info")
        expect([status, body["error"], body["detail"]])
          .to eq([401, "token_outdated", Samagotchi::ParticipantMessages::TOKEN_OUTDATED])
        expect(body["detail"]).to eq("this link is from an older chi — ask the owner for a new link")
        status, _h, page = call("/")
        expect(status).to eq(401)
        expect(page).to include("<p id=\"ended\">This link is from an older chi — ask the owner for a new link.</p>")
        expect(page).not_to include("access token needed")
        # Opened as a person does: the link's ?token=, and an old cookie.
        status, _h, page = call("/?token=#{token}", bearer: nil)
        expect(status).to eq(401)
        expect(page).to include("This link is from an older chi — ask the owner for a new link.")
        status, _h, page = call("/", bearer: nil, headers: { "HTTP_COOKIE" => "chi_token=#{token}" })
        expect(status).to eq(401)
        expect(page).to include("This link is from an older chi — ask the owner for a new link.")
        expect(File.binread(grants.path)).to eq(before)
      end
    end

    it "is revoked when its session was archived or is gone, whoever did it" do
      token
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      expect(json("/api/info").last["error"]).to eq("token_revoked")
      expect(grants.find(issued.grant.id).revoked_by).to eq("archive")

      gone = Samagotchi::Participants.invite(grants, session_id: other.id, name: "Kim", state_dir: state_dir)
      File.delete(Samagotchi::Session.session_file(other.id, state_dir: state_dir))
      expect(json("/api/info", bearer: gone.token).last["error"]).to eq("token_revoked")
      expect(grants.find(gone.grant.id).revoked_by).to eq("gone")
    end

    it "is refused when its session was archived, even on a store a newer chi wrote (no revoke written)" do
      token
      path = grants.path
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("version" => 3)))
      before = File.binread(path)
      Samagotchi::ArchiveStore.archive(session.id, state_dir: state_dir)
      expect(json("/api/info")).to eq([401, json("/api/info").last])
      expect(json("/api/info").last["error"]).to eq("token_revoked")
      expect(File.binread(path)).to eq(before)
    end

    it "audits at most REFUSED_AUDIT_KEYS refusals a minute, however many paths are tried" do
      stub_const("Samagotchi::Web::ParticipantAccess::REFUSED_AUDIT_KEYS", 5)
      12.times { |i| call("/api/sessions/#{session.id}/context/n#{i}") }
      expect(audit.count { |line| line["event"] == "refused" }).to eq(5)
      expect(app.instance_variable_get(:@participant_refused)["not_permitted"].size).to eq(5)
    end

    it "keeps a bound refusal's audit line when another reason filled its cap (one cap per reason)" do
      stub_const("Samagotchi::Web::ParticipantAccess::REFUSED_AUDIT_KEYS", 3)
      6.times { |i| call("/api/sessions/#{session.id}/context/n#{i}") }
      bound = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Kim", state_dir: state_dir)
      grants.send(:update) { |all| [all.map { |g| g.id == bound.grant.id ? g.with(identity: "kim@corp.test") : g }, nil] }
      expect(json("/api/info", bearer: bound.token).last["error"]).to eq("token_bound")
      reasons = audit.select { |line| line["event"] == "refused" }.map { |line| line["reason"] }
      expect(reasons.tally).to eq("not_permitted" => 3, "token_bound" => 1)
    end

    it "is token_bound on the LAN for a grant bound to an identity (only an auth proxy can carry one)" do
      id = issued.grant.id
      grants.send(:update) { |all| [all.map { |g| g.id == id ? g.with(identity: "alex@corp.test") : g }, nil] }
      expect(json("/api/info")).to eq([401, { "error" => "token_bound", "detail" => Samagotchi::ParticipantMessages::TOKEN_BOUND }])
      expect(json("/api/info", peer: "127.0.0.1").first).to eq(401)
      expect(audit.find { |line| line["event"] == "refused" }).to include("reason" => "token_bound", "identity" => "(none)")
    end

    it "is a plain 401 for a token no grant was issued for" do
      expect(json("/api/info", bearer: "chp_#{"x" * 43}").last["error"]).to eq("unauthorized")
    end
  end

  describe "a participant's stream (#stream_running)" do
    it "runs while the grant works and stops once it is revoked or expired; the owner's follows the server only" do
      principal = app.send(:principal_for, Rack::Request.new(Rack::MockRequest.env_for("/", "HTTP_AUTHORIZATION" => "Bearer #{token}",
                                                                                               "REMOTE_ADDR" => phone)))
      running = app.send(:stream_running, principal)
      expect(running.call).to be(true)
      Samagotchi::Participants.revoke(grants, session_id: session.id, state_dir: state_dir)
      expect(running.call).to be(false)

      other_grant = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Kim", state_dir: state_dir)
      expiring = app.send(:stream_running, Samagotchi::Web::Principal.new(kind: :participant, grant: other_grant.grant))
      expect(expiring.call).to be(true)
      now[0] += Samagotchi::Grants::DEFAULT_TTL
      expect(expiring.call).to be(false)

      expect(app.send(:stream_running, Samagotchi::Web::Principal::OWNER).call).to be(true)
    end
  end

  it "leaves the owner's requests as they were (the owner's token, on loopback and on the LAN)" do
    token
    expect(call("/", peer: "127.0.0.1", bearer: owner_token)[2]).to include(%(data-viewer-kind="owner"))
    expect(call("/", bearer: owner_token)[2]).to include(%(data-viewer-kind="owner"))
    expect(json("/api/info", bearer: owner_token).last.keys).to include("pid", "cwd", "lan")
  end
end
