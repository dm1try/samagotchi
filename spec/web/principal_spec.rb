# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/web/principal"
require "samagotchi/participant_audience"

# Who a chi web request is (App#principal_for), and the action column
# of the route table it is checked against. A participant's grants and gate
# are spec/web/participant_gate_spec.rb's.
RSpec.describe Samagotchi::Web::Principal do
  describe "the owner" do
    subject(:owner) { described_class::OWNER }

    it "is the owner and may use every route: it holds every registered privilege" do
      expect(owner).to be_owner
      expect(owner.privileges).to eq(Samagotchi::Web::Roles::OWNER)
      expect(owner.permits?(:sessions)).to be(true)
      expect(owner.permits?(:view_session)).to be(true)
      expect(Samagotchi::Web::Privileges::REGISTRY.map(&:name)).to all(satisfy { |name| owner.permits?(name) })
    end

    it "refuses to check a privilege no one registered, a role's name among them" do
      expect { owner.permits?(:admin) }.to raise_error(Samagotchi::Web::Privileges::Unknown)
      expect { owner.permits?(:owner) }.to raise_error(Samagotchi::Web::Privileges::Unknown)
      expect { owner.permits?(:participant) }.to raise_error(Samagotchi::Web::Privileges::Unknown)
    end

    it "permits every bundle privilege (a dotted <bundle>.<action> name), through Roles.holds?" do
      expect(owner.permits?("knowledge.manage")).to be(true)
      expect(owner.permits?("anything.at_all")).to be(true)
    end

    it "authors no turn (nil: an owner's turn carries no author)" do
      expect(owner.author).to be_nil
    end

    it "reads no audience: the owner's own stream and show" do
      expect(owner.audience).to be_nil
    end
  end

  describe "anyone else" do
    subject(:other) { described_class.new(kind: :participant, grant: grant) }

    let(:grant) { Struct.new(:author).new("p:p_0123abcd") }

    it "may use only a participant's route: it holds a participant's privileges" do
      expect(other).not_to be_owner
      expect(other.privileges).to eq(Samagotchi::Web::Roles::PARTICIPANT)
      expect(other.permits?(:view_session)).to be(true)
      expect(other.permits?(:sessions)).to be(false)
    end

    it "holds nothing as any other kind" do
      nobody = described_class.new(kind: :visitor, grant: grant)
      expect(nobody.privileges).to be_empty
      expect(nobody.permits?(:view_session)).to be(false)
      expect(nobody.permits?(:sessions)).to be(false)
    end

    it "permits no bundle privilege (Roles::BUNDLE lists none for a participant), and still raises on an unknown core name" do
      expect(other.permits?("knowledge.manage")).to be(false)
      nobody = described_class.new(kind: :visitor, grant: grant)
      expect(nobody.permits?("knowledge.manage")).to be(false)
      expect { other.permits?("nope") }.to raise_error(Samagotchi::Web::Privileges::Unknown)
    end

    it "authors its turns through its grant" do
      expect(other.author).to eq("p:p_0123abcd")
    end

    it "reads the audience its grant's role names, its viewer the grant's id (never the request's)" do
      grant = Struct.new(:id, :role, :author).new("p_0123abcd", "participant", "p:p_0123abcd")
      ref = described_class.new(kind: :participant, grant: grant).audience
      expect(ref).to eq(Samagotchi::Web::AudienceRef.new(name: "participant", viewer: "p_0123abcd"))
    end

    it "reads none for a grant whose role names no audience" do
      grant = Struct.new(:id, :role, :author).new("p_0123abcd", "reviewer", "p:p_0123abcd")
      expect(described_class.new(kind: :participant, grant: grant).audience).to be_nil
    end

    it "names only audiences a registered role serves (every audience's role is a Roles::BY_NAME key)" do
      expect(Samagotchi::Web::AudienceRef::BY_ROLE.values).to all(satisfy { |name| Samagotchi::Web::Roles::BY_NAME.key?(name.to_sym) })
      expect(Samagotchi::Web::AudienceRef::BY_ROLE["participant"]).to eq(Samagotchi::ParticipantAudience::NAME)
      expect(Samagotchi::ParticipantAudience::ROLE).to eq(:participant)
    end
  end
end

RSpec.describe Samagotchi::Web::App, "principals and route permissions" do
  let(:token) { "t0ken-t0ken-t0ken-t0ken-t0ken-t0ken-t0ken" }
  let(:lan_ip) { "192.168.1.55" }
  let(:state_dir) { Dir.mktmpdir("web-principal") }
  let(:public_dir) do
    Dir.mktmpdir("web-principal-public").tap { |dir| File.write(File.join(dir, "index.html"), "<html>chi</html>") }
  end
  let(:lan) { { ip: lan_ip, token: token } }
  let(:app) { described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0, lan: lan) }

  after do
    FileUtils.remove_entry(state_dir)
    FileUtils.remove_entry(public_dir)
  end

  def request(path, peer:, headers: {})
    env = Rack::MockRequest.env_for(path, **headers)
    env["HTTP_HOST"] = "#{lan_ip}:4567"
    env["REMOTE_ADDR"] = peer
    Rack::Request.new(env)
  end

  describe "the route table" do
    it "gives every route a registered privilege, and a route without one fails here" do
      rows = described_class.const_get(:ROUTES)
      names = Samagotchi::Web::Privileges::REGISTRY.map(&:name)
      expect(rows).not_to be_empty
      rows.each do |row|
        verb, pattern, handler, permission, kind, *rest = row
        label = "#{verb} #{pattern.source} (#{handler})"
        expect(permission).to be_a(Symbol), "#{label} has no permission"
        expect(names).to include(permission.to_s), "#{label}: #{permission.inspect} is no registered privilege"
        expect([nil, :session]).to include(kind), "#{label}: #{kind.inspect} is not a route kind"
        expect(rest).to be_empty, "#{label} has extra columns: #{rest.inspect}"
      end
    end

    it "names an action on every row, never a role, and the owner holds each one" do
      described_class.const_get(:ROUTES).each do |verb, pattern, handler, permission|
        label = "#{verb} #{pattern.source} (#{handler})"
        expect(Samagotchi::Web::Roles::BY_NAME.keys).not_to include(permission), "#{label} names a role"
        expect(Samagotchi::Web::Principal::OWNER.permits?(permission)).to be(true), label
      end
    end

    it "lets a participant use only the page, the info, their session's show and filtered stream, its turns, their own turn's stop, the working set and waits (P2, P3b, P4a), Verify fresh, the fragment trade, their own images and their own prompt history" do
      who = Samagotchi::Web::Principal.new(kind: :participant, grant: Struct.new(:author).new("p:p_0123abcd"))
      participant = described_class.const_get(:ROUTES).select { |row| who.permits?(row[3]) }.map { |row| row[2] }
      # handle_token: POST /api/token, a link's #token= traded for the cookie (a no-op 204 past the gate).
      expect(participant).to contain_exactly(:serve_index, :handle_info, :handle_show, :handle_stream, :handle_turn,
                                             :handle_dequeue_turn, :handle_resolve, :handle_wait_prepare, :handle_wait, :handle_token,
                                             :handle_verify_fresh, :handle_cancel, :handle_working_set, :handle_image_upload,
                                             :handle_image, :handle_prompt_history)
    end
  end

  # The action column read as privileges permits the owner and a
  # participant exactly what the old rule (owner? || :participant) did: the
  # owner every route, a participant only one the old column marked
  # :participant (its handlers below). A principal of any other kind (none
  # is built today; no principal at all is a 401 before ROUTES) holds
  # nothing. Written out here, not derived from the registry or the roles.
  describe "the route table read as privileges" do
    let(:grant) { Struct.new(:author).new("p:p_0123abcd") }
    let(:principals) do
      { owner: Samagotchi::Web::Principal::OWNER,
        participant: Samagotchi::Web::Principal.new(kind: :participant, grant: grant),
        nobody: Samagotchi::Web::Principal.new(kind: :visitor, grant: nil) }
    end

    let(:participant_handlers) do
      %i[serve_index handle_info handle_show handle_stream handle_turn handle_dequeue_turn handle_resolve
         handle_wait_prepare handle_wait handle_token handle_verify_fresh handle_cancel handle_working_set
         handle_image_upload handle_image handle_prompt_history]
    end

    def rule(who, handler)
      case who
      when :owner then true
      when :participant then participant_handlers.include?(handler)
      else false
      end
    end

    it "permits each row to the owner and a participant exactly as the old rule did, and to nobody else" do
      described_class.const_get(:ROUTES).each do |verb, pattern, handler, permission|
        principals.each do |who, principal|
          expect(principal.permits?(permission)).to eq(rule(who, handler)),
                                                    "#{verb} #{pattern.source} (#{handler}) for #{who}"
        end
      end
    end
  end

  # Who reaches which row, frozen: generated once from main (87344b8b3,
  # before the column named actions) and written out, never derived from
  # the column or the roles. A row's privilege may change; who reaches it
  # may not. A new route the participant reaches needs its line here.
  describe "the rows each principal reaches (frozen)" do
    let(:participant_rows) do
      [
        ["GET", "\\A/(?:index\\.html)?\\z"],
        ["GET", "\\A/api/sessions/resolve\\z"],
        ["GET", "\\A/api/info\\z"],
        ["POST", "\\A/api/token\\z"],
        ["GET", "\\A/api/sessions/([^/]+)/stream\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/cancel\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/turn/([^/]+)/dequeue\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/turn\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/wait/prepare\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/wait\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/verdicts/([^/]+)/fresh\\z"],
        ["POST", "\\A/api/sessions/([^/]+)/images\\z"],
        ["GET", "\\A/api/sessions/([^/]+)/images/([^/]+)\\z"],
        ["GET", "\\A/api/sessions/([^/]+)/working_set\\z"],
        ["GET", "\\A/api/sessions/([^/]+)/prompt_history\\z"],
        ["GET", "\\A/api/sessions/([^/]+)\\z"]
      ]
    end
    let(:rows) { described_class.const_get(:ROUTES) }
    let(:grant) { Struct.new(:author).new("p:p_0123abcd") }

    def reached_by(principal) = rows.select { |row| principal.permits?(row[3]) }.map { |row| [row[0], row[1].source] }

    it "lets a participant reach exactly the 16 rows they reached before" do
      expect(reached_by(Samagotchi::Web::Principal.new(kind: :participant, grant: grant))).to eq(participant_rows)
    end

    it "lets the owner reach every row (88), and a principal of any other kind none" do
      expect(rows.size).to eq(88)
      expect(reached_by(Samagotchi::Web::Principal::OWNER).size).to eq(88)
      expect(reached_by(Samagotchi::Web::Principal.new(kind: :visitor, grant: nil))).to be_empty
    end
  end

  describe "#principal_for" do
    it "is nobody for a loopback peer with no token on the LAN (a pair participant's shell runs here)" do
      %w[127.0.0.1 ::1 ::ffff:127.0.0.1].each do |peer|
        expect(app.send(:principal_for, request("/api/sessions", peer: peer))).to be_nil, peer
      end
      bearer = request("/api/sessions", peer: "127.0.0.1", headers: { "HTTP_AUTHORIZATION" => "Bearer #{token}" })
      expect(app.send(:principal_for, bearer)).to be_owner
    end

    it "is the owner for a loopback peer, with no token, when chi web isn't on the LAN" do
      plain = described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0)
      expect(plain.send(:principal_for, request("/api/sessions", peer: "127.0.0.1"))).to eq(Samagotchi::Web::Principal::OWNER)
    end

    it "is the owner for any peer when chi web isn't on the LAN" do
      plain = described_class.new(state_dir: state_dir, public_dir: public_dir, bridge_wait_timeout: 0)
      expect(plain.send(:principal_for, request("/api/sessions", peer: "192.168.1.20"))).to be_owner
    end

    it "is the owner for a LAN peer with the token as a Bearer header or the cookie" do
      bearer = request("/api/sessions", peer: "192.168.1.20", headers: { "HTTP_AUTHORIZATION" => "Bearer #{token}" })
      cookie = request("/api/sessions", peer: "192.168.1.20", headers: { "HTTP_COOKIE" => "chi_token=#{token}" })
      expect(app.send(:principal_for, bearer)).to be_owner
      expect(app.send(:principal_for, cookie)).to be_owner
    end

    it "is nobody for a LAN peer without the token, or with a wrong one" do
      expect(app.send(:principal_for, request("/api/sessions", peer: "192.168.1.20"))).to be_nil
      wrong = request("/api/sessions", peer: "192.168.1.20", headers: { "HTTP_AUTHORIZATION" => "Bearer nope" })
      expect(app.send(:principal_for, wrong)).to be_nil
    end

    it "reads only ?token= on the page's token trade, not the cookie" do
      trade = request("/?token=nope", peer: "192.168.1.20", headers: { "HTTP_COOKIE" => "chi_token=#{token}" })
      expect(app.send(:principal_for, trade)).to be_nil
      expect(app.send(:principal_for, request("/?token=#{token}", peer: "192.168.1.20"))).to be_owner
    end
  end

  describe "#route" do
    it "hands the handler the request's principal" do
      seen = nil
      allow(app).to receive(:handle_info) do |req|
        seen = app.send(:principal, req)
        [200, {}, []]
      end
      env = Rack::MockRequest.env_for("/api/info", "HTTP_AUTHORIZATION" => "Bearer #{token}")
      env["HTTP_HOST"] = "#{lan_ip}:4567"
      env["REMOTE_ADDR"] = "192.168.1.20"
      app.call(env)
      expect(seen).to eq(Samagotchi::Web::Principal::OWNER)
    end

    it "refuses a route only the owner's role reaches to a principal that isn't the owner (403 not_permitted)" do
      grant = Samagotchi::Grants::Grant.new(id: "p_0123abcd", session_id: "s1", digest: "d", name: "Alex",
                                            role: "reviewer", created_at: nil, expires_at: nil, revoked_at: nil,
                                            revoked_by: nil, last_used_at: nil)
      other = Samagotchi::Web::Principal.new(kind: :participant, grant: grant)
      allow(app).to receive(:principal_for).and_return(other)
      allow(app).to receive(:participant_seen)
      env = Rack::MockRequest.env_for("/api/sessions")
      env["HTTP_HOST"] = "127.0.0.1:4567"
      env["REMOTE_ADDR"] = "127.0.0.1"
      status, _headers, body = app.call(env)
      expect(status).to eq(403)
      expect(JSON.parse(body.join)["error"]).to eq("not_permitted")
    end
  end
end
