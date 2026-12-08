# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/participants_bundle"
require "samagotchi/plugin/context"
require "samagotchi/plugin/session_grants"
require "samagotchi/participant_grants"
require "samagotchi/analytics_file"
require "samagotchi/asker_link"

# ctx.grants (Plugin::SessionGrants over core's store, Store): each method
# on a real store in a tmp state dir, the link from the asker's chi web
# facts or this machine's, and each refusal's words and field.
RSpec.describe Samagotchi::Plugin::SessionGrants, :participants_installed do
  let(:root) { Dir.mktmpdir("session-grants") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  # This machine as a terminal's ask finds it: no public URL, its chi web
  # on +web+ (no LAN address unless given one).
  let(:web) { Struct.new(:ip, :port).new(nil, 4567) }
  let(:local) do
    probe = -> { web }
    Struct.new(:probe) do
      def asker_link(&) = Samagotchi::AskerLink.this_machine(nil, probe, &)
    end.new(probe)
  end
  let(:store) { described_class::Store.new(session.id, state_dir: state_dir, local: -> { local }) }
  let(:grants) { described_class.new("participants", -> { store }) }
  let(:core) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }

  after { FileUtils.remove_entry(root) }
  # As a private command's handler (the gate, decision l), but in "the gate".
  around { |example| Samagotchi::Plugin.private_command(true) { example.run } }

  def error_of
    yield
    raise "no error"
  rescue Samagotchi::Plugin::CommandError => e
    [e.message, e.field]
  end

  describe "#invite" do
    it "makes a token link on this machine's chi web for a terminal's ask, which opens here only" do
      invite = grants.invite(name: "Alex", cap: 2)

      expect(invite.link).to match(%r{\Ahttp://127\.0\.0\.1:4567/\?token=chp_\S+#s=#{session.id}\z})
      expect(invite.local_only?).to be(true)
      expect(invite.grant).to have_attributes(name: "Alex", state: :active, cap: 2.0)
      expect(invite.grant.expires_at).to be_a(Time)
      expect(invite).to be_frozen
      expect(core.list(session_id: session.id).map(&:id)).to eq([invite.grant.id])
    end

    it "is not local only when this machine's chi web has a LAN address" do
      web.ip = "192.0.2.7"
      invite = grants.invite(name: "Alex")

      expect(invite.link).to start_with("http://192.0.2.7:4567/?token=")
      expect(invite.local_only?).to be(false)
    end

    it "builds the link from chi web's facts: a public URL gives a code link" do
      asker = Samagotchi::AskerLink.from_wire({ "origin" => "https://chi.example.test", "identity_header" => nil,
                                                "base" => nil, "lan" => true })
      invite = Samagotchi::AskerLink.as(asker) { grants.invite(name: "Alex") }

      expect(invite.link).to start_with("https://chi.example.test/#code=chc_")
      expect(invite.local_only?).to be(false)
    end

    it "builds the link from chi web's facts: a base gives a token link, lan false says here only" do
      asker = Samagotchi::AskerLink.from_wire({ "origin" => nil, "base" => "http://127.0.0.1:4567/", "lan" => false })
      invite = Samagotchi::AskerLink.as(asker) { grants.invite(name: "Alex") }

      expect(invite.link).to start_with("http://127.0.0.1:4567/?token=chp_")
      expect(invite.local_only?).to be(true)
    end

    it "gives two askers on two threads their own link" do
      askers = %w[http://192.0.2.1:4567/ http://192.0.2.2:4567/].map do |base|
        Samagotchi::AskerLink.from_wire({ "base" => base, "lan" => true })
      end
      ready = Queue.new
      go = Queue.new
      threads = askers.each_with_index.map do |asker, i|
        Thread.new do # thread-ok: a spec's own two askers, joined below
          # A thread's own mark: the handler's thread is marked, not others.
          Samagotchi::Plugin.private_command(true) do
            Samagotchi::AskerLink.as(asker) do
              ready << i
              go.pop
              grants.invite(name: "P#{i}").link
            end
          end
        end
      end
      2.times { ready.pop }
      2.times { go << :go }
      threads.each_with_index { |thread, i| join!(thread, "asker #{i}") }
      links = threads.map(&:value)

      expect(links[0]).to start_with("http://192.0.2.1:4567/")
      expect(links[1]).to start_with("http://192.0.2.2:4567/")
    end

    it "shows no link or token in any inspect" do
      invite = grants.invite(name: "Alex")
      token = invite.link[/token=(chp_[^#&]+)/, 1]

      [invite, invite.grant, grants, store].each do |value|
        expect(value.inspect).not_to include(token)
        expect(value.to_s).not_to include(token)
      end
    end

    it "refuses each bad value with the store's words, naming its field" do
      expect(error_of { grants.invite(name: "  ") }).to eq(["name: a participant needs a name", "name"])
      expect(error_of { grants.invite(name: "A", expires: "3w") })
        .to eq(["expires: Nh or Nd, 1h to 30d (e.g. 3d)", "expires"])
      expect(error_of { grants.invite(name: "A", cap: 5000) }).to eq(["cap: #{Samagotchi::Grants::CAP_RANGE}", "cap"])
      expect(error_of { grants.invite(name: "A", identity: "not an email") })
        .to eq(["identity: #{Samagotchi::Grants::BadIdentity.new.message}", "identity"])
      expect(error_of { grants.invite(name: "A", identity: "alex@example.com") })
        .to eq(["identity: #{Samagotchi::Grants::Unbindable.new.message}", "identity"])
      expect(core.list(session_id: session.id)).to eq([])
    end
  end

  describe "#list, #usage and #terms" do
    it "lists frozen views with Times, revoked_by and active?" do
      kept = grants.invite(name: "Alex").grant
      gone = grants.invite(name: "Sam").grant
      grants.revoke(gone.id)
      rows = grants.list

      expect(rows.map { |row| [row.name, row.state, row.active?, row.revoked_by] })
        .to eq([["Alex", :active, true, nil], ["Sam", :revoked, false, "owner"]])
      expect(rows.first.last_used_at).to be_nil
      expect(rows.first.expires_at).to be_a(Time)
      expect(rows).to be_frozen.and(all(be_frozen))
      expect(rows.first.id).to eq(kept.id)
    end

    it "gives each participant's turns and spend, zeros for one with none" do
      alex = grants.invite(name: "Alex").grant
      sam = grants.invite(name: "Sam").grant
      dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      File.write(Samagotchi::AnalyticsFile.path(dir),
                 JSON.generate({ "turn_records" => [{ "id" => "t1", "author" => "p:#{alex.id}", "cost" => 0.5 }] }))

      expect(grants.usage).to eq(alex.id => { turns: 1, cost: 0.5 }, sam.id => { turns: 0, cost: 0.0 })
    end

    it "gives the share warning and the asker's identity header" do
      expect(grants.terms.warning).to start_with("#{session.id[0, 8]}: a participant's turns act")
      expect(grants.terms.identity_header).to be_nil

      asker = Samagotchi::AskerLink.from_wire({ "origin" => "https://chi.example.test", "identity_header" => "X-Email" })
      expect(Samagotchi::AskerLink.as(asker) { grants.terms.identity_header }).to eq("X-Email")
    end
  end

  describe "#set_cap and #revoke" do
    it "caps and revokes by id, every one with none" do
      alex = grants.invite(name: "Alex").grant
      grants.invite(name: "Sam")

      expect(grants.set_cap(alex.id, 5).cap).to eq(5.0)
      expect(grants.revoke(alex.id).map(&:name)).to eq(["Alex"])
      expect(grants.revoke.map(&:name)).to eq(["Sam"])
    end

    it "refuses a bad id, a bad cap and one that isn't active, in the store's words" do
      expect(error_of { grants.set_cap("alex", 5) }).to eq(["who: not a participant id (p_ and 8 hex): alex", "who"])
      expect(error_of { grants.set_cap("p_00000000", -1) }).to eq(["cap: #{Samagotchi::Grants::CAP_RANGE}", "cap"])
      expect(error_of { grants.set_cap("p_00000000", 5) })
        .to eq([Samagotchi::Participants.no_participant("p_00000000", session.id), nil])
      expect(error_of { grants.revoke("nope") }.last).to eq("who")
    end
  end

  it "refuses with no session" do
    none = described_class.new("participants", -> {})
    expect(error_of { none.list }).to eq(["no session yet", nil])
  end

  context "without the participants bundle", participants_installed: false do
    it "refuses an invite in ShareTerms' words" do
      allow(Samagotchi::ShareTerms).to receive(:installed?).and_return(false)
      expect(error_of { grants.invite(name: "Alex") }).to eq([Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL, nil])
    end
  end

  # Decision l: outside a private command's handler (a tool, a hook, a
  # public command) the three changing words are refused first thing,
  # before any value check, and the store is not touched; the three
  # reading words work.
  describe "the gate" do
    around { |example| Samagotchi::Plugin.private_command(false) { example.run } }

    let(:grants_file) { Samagotchi::Grants.path(state_dir: state_dir) }

    it "refuses invite, set_cap and revoke with no mark, nothing written, before any value is checked" do
      alex = Samagotchi::Plugin.private_command(true) { grants.invite(name: "Alex", cap: 2) }.grant.id
      before = File.binread(grants_file)
      expect(error_of { grants.invite(name: "Bo") })
        .to eq(["ctx.grants.invite runs only in a private command (chi.command … private: true)", nil])
      expect(error_of { grants.invite(name: "  ", cap: -1) }.first).to start_with("ctx.grants.invite runs only")
      expect(error_of { grants.set_cap(alex, 5) })
        .to eq(["ctx.grants.set_cap runs only in a private command (chi.command … private: true)", nil])
      expect(error_of { grants.set_cap("bad", "lots") }.first).to start_with("ctx.grants.set_cap runs only")
      expect(error_of { grants.revoke(alex) })
        .to eq(["ctx.grants.revoke runs only in a private command (chi.command … private: true)", nil])
      expect(error_of { grants.revoke }.first).to start_with("ctx.grants.revoke runs only")

      expect(File.binread(grants_file)).to eq(before)
      expect(grants.list.map { |person| [person.name, person.cap, person.state] }).to eq([["Alex", 2.0, :active]])
      expect(grants.usage).to eq(alex => { turns: 0, cost: 0.0 })
      expect(grants.terms.warning).to include(session.id[0, 8])
    end

    it "clears the mark after the block, a raise too, and a nested unmarked run is refused" do
      expect { Samagotchi::Plugin.private_command(true) { raise "kaput" } }.to raise_error(RuntimeError, "kaput")
      expect(Samagotchi::Plugin.in_private_command?).to be(false)
      Samagotchi::Plugin.private_command(true) do
        expect(Samagotchi::Plugin.in_private_command?).to be(true)
        expect(error_of { Samagotchi::Plugin.private_command(false) { grants.revoke } }.first).to start_with("ctx.grants.revoke runs only")
        expect(Samagotchi::Plugin.in_private_command?).to be(true)
      end
    end
  end
end
