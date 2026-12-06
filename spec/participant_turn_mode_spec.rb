# frozen_string_literal: true

require "time"
require "samagotchi/participant_turn_mode"
require "samagotchi/participants"
require "samagotchi/verify_fresh_origin"
require "samagotchi/session"

RSpec.describe Samagotchi::ParticipantTurnMode do
  let(:now) { Time.utc(2026, 11, 14, 12) }
  let(:anchor) { Samagotchi::VerifyAnchor.from({ turn_id: "t1", quote: "the claim" }) }

  def entry(role: "participant", removed_at: nil, expires_at: (now + 3600).iso8601)
    Samagotchi::Participants::Entry.new(id: "p_0123abcd", name: "Sam", role: role, added_at: now.iso8601,
                                        expires_at: expires_at, removed_at: removed_at, cap: nil)
  end

  def session(verify_fresh: nil)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd).tap do |s|
      s.verify_fresh = verify_fresh
    end
  end

  def fresh(author:, mode:) = Samagotchi::VerifyFreshOrigin.new(author: author, mode: mode, of: "t2", anchor: anchor)

  def mode_of(entry, session) = described_class.of(entry: entry, session: session, now: now)

  it "runs a current pair invite's turn in a session" do
    expect(mode_of(entry, session)).to eq(:pair)
  end

  it "refuses no invite, a revoked or expired one, and anything that isn't an entry, as revoked" do
    expect(mode_of(nil, session)).to eq(:revoked)
    expect(mode_of(entry(removed_at: now.iso8601), session)).to eq(:revoked)
    expect(mode_of(entry(expires_at: (now - 1).iso8601), session)).to eq(:revoked)
    expect(mode_of(entry(expires_at: "never"), session)).to eq(:revoked)
    expect(mode_of(Struct.new(:role).new("participant"), session)).to eq(:revoked)
    expect(mode_of("pair", session)).to eq(:revoked)
  end

  it "refuses an older chi's invite (role reviewer) as revoked, current or not" do
    expect(mode_of(entry(role: "reviewer"), session)).to eq(:revoked)
    expect(mode_of(entry(role: nil), session)).to eq(:revoked)
    expect(mode_of(entry(role: "reviewer", removed_at: now.iso8601), session)).to eq(:revoked)
  end

  it "has three modes: only pair runs" do
    expect(described_class::MODES).to eq(%i[pair revoked not_invited])
  end

  it "refuses a turn with no session as not invited" do
    expect(mode_of(entry, nil)).to eq(:not_invited)
  end

  it "runs a participant's own pair Verify fresh child, refuses one an older chi saved read-only as not invited" do
    expect(mode_of(entry, session(verify_fresh: fresh(author: "p:p_0123abcd", mode: "pair")))).to eq(:pair)
    expect(mode_of(entry, session(verify_fresh: fresh(author: "p:p_0123abcd", mode: "review")))).to eq(:not_invited)
    expect(mode_of(entry, session(verify_fresh: Samagotchi::VerifyFreshOrigin::INVALID))).to eq(:not_invited)
    saved = { "author" => "p:p_0123abcd", "mode" => "pair", "of" => "t2",
              "anchor" => { "turn_id" => "3f9a1c2e-0000-4000-8000-000000000001", "quote" => "the claim" } }
    expect(Samagotchi::VerifyFreshOrigin.of(saved)).to have_attributes(mode: "pair", author: "p:p_0123abcd")
    expect(Samagotchi::VerifyFreshOrigin.of(saved.merge("mode" => "review"))).to eq(Samagotchi::VerifyFreshOrigin::INVALID)
  end

  it "refuses a participant's turn in the owner's own Verify fresh child as not invited" do
    expect(mode_of(entry, session(verify_fresh: fresh(author: nil, mode: nil)))).to eq(:not_invited)
  end
end
