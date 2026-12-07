# frozen_string_literal: true

require "spec_helper"
require "support/participants_bundle"
require "support/worker_links"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/share_terms"

# chi web on a machine without the participants bundle (the default: not
# installed; docs/internals/participants.md, Sharing needs the bundle):
# no Invite (409 with ShareTerms' words), the owner's list and revoke
# still work, a participant's send and Stop are refused at the route (no
# worker is asked or spawned), and the owner's context has no panels. With
# it installed, a live worker that serves no participant audience refuses
# their send with the no-audience words.
RSpec.describe Samagotchi::Web::App, "without the participants bundle" do
  include WorkerLinks

  let(:lan_ip) { "192.168.1.55" }
  let(:owner_token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:root) { File.realpath(Dir.mktmpdir("web-participants-not-installed")) }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:app) { described_class.new(state_dir: state_dir, bridge_wait_timeout: 0, grants: grants, lan: { ip: lan_ip, token: owner_token }) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  # A link issued before (another chi, or before the bundle was removed).
  let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Alex", state_dir: state_dir) }

  after { FileUtils.remove_entry(root) }

  def call(method, path, token:, body: nil)
    env = Rack::MockRequest.env_for(path, method: method, input: body ? JSON.generate(body) : "", "CONTENT_TYPE" => "application/json")
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = "192.168.1.20"
    env["HTTP_AUTHORIZATION"] = "Bearer #{token}"
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.join)]
  end

  it "is the suite's default: the bundle isn't installed" do
    expect(Samagotchi::InstalledBundles.standing("participants")).to be_nil
    expect(Samagotchi::ShareTerms.installed?).to be(false)
  end

  it "refuses an Invite (409, ShareTerms' words) and says so before it; lists and revokes the links there are" do
    issued
    status, body = call("POST", "/api/sessions/#{session.id}/participants", token: owner_token, body: { name: "Sam" })
    expect([status, body["error"], body["detail"]]).to eq([409, "participants_not_installed", Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL])
    expect(Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL).to eq("Sharing needs the participants bundle: chi bundle install participants")

    status, body = call("GET", "/api/sessions/#{session.id}/participants", token: owner_token)
    expect(status).to eq(200)
    expect(body["warning"]).to eq(Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL)
    expect(body["participants"].map { |row| row["name"] }).to eq(["Alex"])

    status, body = call("DELETE", "/api/sessions/#{session.id}/participants?id=#{issued.grant.id}", token: owner_token)
    expect([status, body["revoked"].map { |row| row["id"] }]).to eq([200, [issued.grant.id]])
  end

  it "refuses a participant's send, steer and Stop at the route (503 no_audience, sharing off), asking no worker" do
    allow(Samagotchi::SessionManager).to receive(:deliver_turn)
    allow(app).to receive(:bridge_get_json)
    sharing_off = [503, { "error" => "no_audience", "detail" => Samagotchi::ParticipantMessages::SHARING_OFF }]

    expect(call("POST", "/api/sessions/#{session.id}/turn", token: issued.token, body: { prompt: "hi" })).to eq(sharing_off)
    expect(call("POST", "/api/sessions/#{session.id}/turn", token: issued.token, body: { prompt: "also", delivery: "next_step" }))
      .to eq(sharing_off)
    expect(call("POST", "/api/sessions/#{session.id}/cancel", token: issued.token, body: { turn_id: "t1" })).to eq(sharing_off)
    expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
    expect(app).not_to have_received(:bridge_get_json)
  end

  it "shows the owner no panels of it" do
    status, body = call("GET", "/api/sessions/#{session.id}/context", token: owner_token)
    expect(status).to eq(200)
    expect(body["panels"]).to eq([])
  end

  context "with it installed, a live worker that serves no participant audience", :participants_installed do
    it "refuses a participant's send and Stop with the no-audience words (an older worker, or one started before the install)" do
      allow(app).to receive(:worker_link).and_return(live_link({ port: 4321, version: Samagotchi::VERSION,
                                                                 protocol: Samagotchi::WorkerLink::PROTOCOL, audiences: {} }))
      allow(Samagotchi::SessionManager).to receive(:deliver_turn)
      no_audience = [503, { "error" => "no_audience", "detail" => Samagotchi::ParticipantMessages::NO_AUDIENCE }]

      expect(call("POST", "/api/sessions/#{session.id}/turn", token: issued.token, body: { prompt: "hi" })).to eq(no_audience)
      expect(call("POST", "/api/sessions/#{session.id}/cancel", token: issued.token, body: { turn_id: "t1" })).to eq(no_audience)
      expect(Samagotchi::SessionManager).not_to have_received(:deliver_turn)
    end
  end
end
