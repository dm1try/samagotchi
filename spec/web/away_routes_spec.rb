# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/web/push"
require "samagotchi/grants"
require "samagotchi/participants"
require "support/session_hubs"

# The two routes of "while you were away" (AwayRoutes, and PushRoutes' page
# report with +look+ in it), over a real app and hub; the rules are
# away_spec's.
RSpec.describe Samagotchi::Web::App, "away routes" do
  let(:owner_token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:lan_ip) { "192.168.1.55" }
  let(:root) { Dir.mktmpdir("web-away-routes") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:file) { File.join(root, "samagotchi", "web_away.json") }
  let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir, installed_versions: Struct.new(:newest).new(nil)) }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:push) { nil }
  let(:app) do
    described_class.new(state_dir: state_dir, bridge_wait_timeout: 0, hub: hub, push: push, grants: grants,
                        lan: { ip: lan_ip, token: owner_token })
  end
  # Every info line: none may carry a name.
  let(:logged) { [] }

  before do
    allow(Samagotchi::PromptHistory).to receive(:signature).and_return(nil)
    allow(Samagotchi::Log).to receive(:info) { |_tag, event, **fields| logged << [event, fields] }
  end

  after do
    stop_session_hubs
    FileUtils.remove_entry(root)
  end

  # The away_* lines only: background threads log their own in between.
  def away_logged = logged.select { |event, _| event.start_with?("away_") }

  def session(title, ended_ago: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root, test_run: false).tap do |s|
      s.title = title
      s.last_turn = { "outcome" => "completed", "ended_at" => (Time.now - ended_ago).iso8601(3), "seconds" => 5.0 } if ended_ago
      s.save(state_dir: state_dir)
    end
  end

  # The owner left +seconds+ ago.
  def left(seconds, session: nil)
    File.write(file, JSON.generate("v" => 1, "here" => (Time.now - seconds).iso8601(3), "session" => session, "draft" => false))
  end

  def post(path, body, token: owner_token)
    env = Rack::MockRequest.env_for(path, method: "POST", input: body.is_a?(String) ? body : JSON.generate(body))
    env.merge!("HTTP_HOST" => "#{lan_ip}:4567", "REMOTE_ADDR" => "192.168.1.20", "CONTENT_TYPE" => "application/json",
               "HTTP_AUTHORIZATION" => "Bearer #{token}")
    status, _, chunks = app.call(env)
    text = chunks.each.to_a.join
    [status, text.empty? ? nil : JSON.parse(text)]
  end

  def look(**) = post("/api/push/presence", { page: "p1", front: true, look: true, touched_ms: nil, session: nil, draft: false, ** })

  it "answers a report that looks with the list, or null, with push off too; an old page's body still gets 204" do
    done = session("Receipt layout", ended_ago: 60)
    left(100)
    expect(look).to eq([200, { "away" => nil }])

    left(7200)
    status, answer = look
    expect(status).to eq(200)
    expect(answer["away"]).to match(
      "since_s" => be_within(2).of(7200), "fixed" => false, "opened" => 0, "counts" => { "need" => 0, "finished" => 1 }, "more" => 0,
      "rows" => [{ "id" => done.id, "group" => "finished", "name" => "Receipt layout", "parent" => nil, "project" => File.basename(root),
                   "dir" => nil, "url" => "/?scope=all#/s/#{done.id}?from=away&at=answer", "state" => "finished", "kind" => nil, "text" => nil,
                   "age_s" => be_within(2).of(60), "draft" => false, "wrote" => nil }]
    )
    expect(look(look: false)).to eq([200, { "away" => nil }])

    expect(post("/api/push/presence", { page: "p1", front: false })).to eq([204, nil])
    expect(post("/api/push/presence", { page: "p1", front: true })).to eq([204, nil])
    expect(JSON.parse(File.read(file)).values_at("session", "list")).to eq([nil, nil])
  end

  context "with push on" do
    let(:push) { Samagotchi::Web::Push::Runtime.new(store: nil, client: nil, origin: "https://x.example") }

    it "gives Presence its report as before, whatever the new fields say" do
      expect(look(touched_ms: "soon", session: 7, draft: "x")).to eq([200, { "away" => nil }])
      expect(push.presence.present?).to be(true)
      expect(look(front: "yes").first).to eq(400)
    end
  end

  it "logs a report's slow open: its numbers and the session's id, nothing else the page sent" do
    slow = { id: "abc", ms: 2400, wait_ms: 90, read_ms: 2000, draw_ms: 310, events: 1323, sent_bytes: 1_700_000, tries: 1 }
    expect(look(slow_open: slow.merge(title: "Secret plan", url: "/?dir=/secret"))).to eq([200, { "away" => nil }])
    expect(look(slow_open: { id: "abc", ms: "Secret", wait_ms: -1, sent_bytes: 1e30, tries: 2 }).first).to eq(200)
    [{ id: "../x", ms: 2000 }, { id: 7, ms: 2000 }, "Secret", nil].each { |bad| expect(look(slow_open: bad).first).to eq(200) }

    expect(logged.select { |event, _| event == "open_slow" }.map(&:last)).to eq([slow.except(:id).merge(sid: "abc"), { sid: "abc", tries: 2 }])
    expect(logged.inspect).not_to match(/secret/i)
  end

  it "opens a row and closes the list: one record each, no name in any" do
    done = session("Secret plan", ended_ago: 60)
    other = session("Secret two", ended_ago: 50)
    left(7200)
    status, answer = post("/api/away", { open: done.id })
    expect([status, answer["away"].values_at("fixed", "opened", "counts")]).to eq([200, [true, 1, { "need" => 0, "finished" => 1 }]])
    expect(answer["away"]["rows"].map { |row| row["id"] }).to eq([other.id])
    expect(post("/api/away", { close: true })).to eq([200, { "away" => nil }])
    expect(away_logged.map(&:first)).to eq(%w[away_shown away_ended])
    expect(logged.inspect + File.read(file)).not_to match(/Secret|#{Regexp.escape(root)}/)
  end

  it "answers 503 for an open or a Close it couldn't keep, a report as ever" do
    done = session("Receipt layout", ended_ago: 60)
    left(7200)
    look(touched_ms: 0)
    lock = File.new(File.join(root, "samagotchi", "web_away.lock"), File::RDWR | File::CREAT)
    lock.flock(File::LOCK_EX)
    stub_const("Samagotchi::Web::Away::Store::LOCK_WAIT", 0.05)
    [{ open: done.id }, { close: true }].each do |body|
      status, answer = post("/api/away", body)
      expect([status, answer["error"]]).to eq([503, "away_failed"])
    end
    expect(look).to eq([200, { "away" => nil }])
    lock.close
    expect(post("/api/away", { close: true })).to eq([200, { "away" => nil }])
    expect(away_logged.map(&:first)).to eq(%w[away_shown away_ended])
  ensure
    lock&.close
  end

  it "knows a session made a moment ago, before the hub's next scan, and takes an open without a touch" do
    hub.scan(tick: false)
    left(100)
    fresh = session("new")
    expect(post("/api/away", { open: fresh.id, touch: false })).to eq([200, { "away" => nil }])
    expect(JSON.parse(File.read(file))["session"]).to be_nil
    post("/api/away", { open: fresh.id })
    expect(JSON.parse(File.read(file))["session"]).to eq(fresh.id)
  end

  it "answers 400 invalid_away on a bad body, 404 for a session it doesn't know" do
    ["", "[]", "{}", { open: 7 }, { close: false }, { close: true, open: "x" }, { end: "sent" }, { open: "x", touch: 1 }].each do |body|
      status, answer = post("/api/away", body)
      expect([status, answer["error"]]).to eq([400, "invalid_away"]), body.inspect
    end
    expect(post("/api/away", { open: "nobody" }).first).to eq(404)
    expect(post("/api/away", { open: "../../etc" }).first).to eq(404)
  end

  it "answers 400 for an id that isn't UTF-8, and takes a page's report with one" do
    session("desk")
    left(7200)
    status, answer = post("/api/away", "{\"open\":\"\xFF\"}".b)
    expect([status, answer["error"]]).to eq([400, "invalid_away"])
    expect(post("/api/push/presence", "{\"page\":\"p\",\"front\":true,\"look\":true,\"touched_ms\":0,\"session\":\"\xFF\"}".b).first).to eq(200)
  end

  it "refuses a participant on both (403), and keeps nothing of theirs" do
    token = Samagotchi::Participants.invite(grants, session_id: session("shared").id, name: "Alex", state_dir: state_dir).token
    [["/api/push/presence", { page: "p", front: true, look: true, touched_ms: 0 }], ["/api/away", { close: true }]].each do |path, body|
      expect(post(path, body, token: token).then { |status, answer| [status, answer["error"]] }).to eq([403, "not_permitted"])
    end
    expect(File.exist?(file)).to be(false)
  end

  it "fixes the list on a line sent from a page, before the line joins the prompt history" do
    session("done", ended_ago: 60)
    left(7200)
    allow(Samagotchi::PromptHistory).to receive(:append) do
      expect(JSON.parse(File.read(file))["list"]).not_to be_nil
    end
    app.send(:record_history, {}, "go on")
    expect(Samagotchi::PromptHistory).to have_received(:append).with("go on")
  end

  it "takes no line of an agent's as the owner's touch" do
    session("done", ended_ago: 60)
    left(7200)
    allow(Samagotchi::PromptHistory).to receive(:append)
    [Samagotchi::ClientId::CLI_SEND, Samagotchi::ClientId::CLI_ANSWER].each { |id| app.send(:record_history, { "client_id" => id }, "go on") }
    expect(JSON.parse(File.read(file))["list"]).to be_nil
    app.send(:record_history, { "client_id" => "web:1" }, "go on")
    expect(JSON.parse(File.read(file))["list"]).not_to be_nil
  end

  it "answers null with no hub" do
    app = described_class.new(state_dir: state_dir, bridge_wait_timeout: 0)
    [{ close: true }, { open: "x" }].each do |body|
      env = Rack::MockRequest.env_for("/api/away", method: "POST", input: JSON.generate(body), "HTTP_HOST" => "127.0.0.1:4567",
                                                   "REMOTE_ADDR" => "127.0.0.1")
      expect(app.call(env).then { |status, _, chunks| [status, chunks.each.to_a.join] }).to eq([200, '{"away":null}'])
    end
  end
end
