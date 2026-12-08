# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "support/participants_bundle"
require "samagotchi/participant_grants"
require "samagotchi/web/public_url"

# The owner's operations on a session's participants (list, terms, invite,
# cap, revoke), which chi web's routes and chi share both call.
RSpec.describe Samagotchi::ParticipantGrants do
  let(:root) { Dir.mktmpdir("participant-grants") }
  let(:state_dir) { File.join(root, "samagotchi", "sessions") }
  let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state_dir)) }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: root).tap do |s|
      s.save(state_dir: state_dir)
      FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state_dir))
    end
  end
  let(:ops) { described_class.new(grants, state_dir: state_dir) }

  after { FileUtils.remove_entry(root) }

  context "without the participants bundle" do
    it "refuses an invite with ShareTerms' code and words, and issues nothing" do
      expect { ops.invite(session.id, name: "Alex", base: "http://h:1/") }
        .to raise_error(described_class::Refused) { |e|
          expect([e.code, e.message]).to eq([Samagotchi::ShareTerms::NOT_INSTALLED, Samagotchi::ShareTerms::NOT_INSTALLED_REFUSAL])
        }
      expect(ops.list(session.id)).to eq([])
    end
  end

  context "with the participants bundle", :participants_installed do
    it "invites with a link on the asker's base, calling a callable base once the grant is issued" do
      asked = []
      invite = ops.invite(session.id, name: "Alex", base: lambda {
        asked << grants.list(session_id: session.id).size
        "http://192.0.2.5:4567/"
      })

      expect(asked).to eq([1])
      expect(invite.link).to eq("http://192.0.2.5:4567/?token=#{invite.token}#s=#{session.id}")
      expect(invite.terms.warning).to start_with("#{session.id[0, 8]}: a participant's turns act")
      expect(ops.list(session.id).map(&:id)).to eq([invite.grant.id])
      expect(invite.inspect).not_to include(invite.token)
    end

    it "builds a public URL's link with a one-time code and never asks the base" do
      public_url = Samagotchi::Web::PublicUrl.from_config(url: "https://chi.example.test")
      invite = described_class.new(grants, state_dir: state_dir, public_url: public_url)
                              .invite(session.id, name: "Alex", base: -> { raise "not asked" })

      code = invite.link[/code=(chc_[^&]+)/, 1]
      expect(invite.link).to eq("https://chi.example.test/#code=#{code}&s=#{session.id}")
      expect(Samagotchi::Web::LinkCodes.for_grants(grants.path).redeem(code)).to eq([:grant, invite.token])
    end

    it "caps an active participant, and refuses one that isn't with Participants' words" do
      invite = ops.invite(session.id, name: "Alex", base: "http://h:1/")
      expect(ops.cap(session.id, invite.grant.id, 5).spend_cap).to eq(5.0)
      expect { ops.cap(session.id, "p_00000000", 5) }
        .to raise_error(Samagotchi::Grants::Invalid, Samagotchi::Participants.no_participant("p_00000000", session.id))
    end

    it "gives each participant's turns and spend from the saved analytics, zeros for none" do
      alex = ops.invite(session.id, name: "Alex", base: "http://h:1/").grant
      sam = ops.invite(session.id, name: "Sam", base: "http://h:1/").grant
      File.write(Samagotchi::AnalyticsFile.path(Samagotchi::Session.session_dir(session.id, state_dir: state_dir)),
                 JSON.generate({ "turn_records" => [{ "id" => "t1", "author" => alex.author, "cost" => 0.25 },
                                                    { "id" => "t2", "author" => alex.author, "cost" => 0.5 }] }))

      expect(ops.usage(session.id)).to eq(alex.id => { turns: 2, cost: 0.75 }, sam.id => { turns: 0, cost: 0.0 })
    end

    it "revokes one participant or every one of the session" do
      first = ops.invite(session.id, name: "A", base: "http://h:1/").grant
      ops.invite(session.id, name: "B", base: "http://h:1/")

      expect(ops.revoke(session.id, id: first.id).map(&:id)).to eq([first.id])
      expect(ops.revoke(session.id).size).to eq(1)
      expect(ops.list(session.id).map(&:revoked_at)).to all(be)
    end
  end
end
