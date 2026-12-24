# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The participants bundle's words (words.rb), ported assert by assert from
# the former chi web participants panel's JS test: the same inputs, the same
# words.
RSpec.describe "The participants bundle's words", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:words) { load_bundle(bundle_dir).namespace::Plugin::Words }
  let(:now) { Time.utc(2026, 10, 23, 12) }
  let(:day) { 24 * 60 * 60 }
  # A ctx.grants.list participant, as the JS test's grant().
  let(:person_class) do
    Struct.new(:id, :name, :state, :cap, :expires_at, :last_used_at, :revoked_by, :identity, keyword_init: true) do
      def active? = state == :active
    end
  end

  def person(**over)
    person_class.new(id: "p_0001abcd", name: "Alex", state: :active, cap: 2.0, expires_at: now + (7 * day),
                     last_used_at: now - 30, revoked_by: nil, identity: nil, **over)
  end

  def usage(cost: 0.5, turns: 3) = { cost: cost, turns: turns }

  it "reads times as people say them" do
    expect(words.until_text(now + (7 * day) - 1, now)).to eq("in 7 days")
    expect(words.until_text(now + (5 * 3600), now)).to eq("in 5 hours")
    expect(words.until_text(now + 90, now)).to eq("in 2 minutes")
    expect(words.until_text(now - 0.001, now)).to eq("ended")
    expect(words.ago_text(nil, now)).to eq("never")
    expect(words.ago_text(now - 10, now)).to eq("just now")
    expect(words.ago_text(now - (5 * 60), now)).to eq("5 min ago")
    expect(words.ago_text(now - (3 * 3600), now)).to eq("3 h ago")
  end

  it "says here now, spend of cap, turns, expiry; marks a reached cap and an ended link" do
    row = words.row(person, usage, now)
    expect(row[:note]).to eq("here now")
    expect(row[:dot]).to eq(:on)
    expect(row[:sub]).to eq("$0.50 of $2.00 · 3 turns · expires in 7 days")
    expect(words.row(person(last_used_at: now - words::HERE_SECONDS - 0.001), usage, now)[:note]).to eq("seen 2 min ago")
    expect(words.row(person, usage(cost: 2), now)[:state]).to eq(:warn)
    ended = words.row(person(state: :revoked, revoked_by: "owner"), usage, now)
    expect(ended.values_at(:group, :note, :dot)).to eq(["Ended", "revoked (owner)", :off])
    expect(ended[:sub]).not_to include("expires")
    expect(words.row(person(state: :expired), usage, now)[:note]).to eq("expired")
    outdated = words.row(person(state: :outdated), usage, now)
    expect(outdated.values_at(:group, :note)).to eq(["Ended", "ended (older link)"])
    expect(outdated[:sub]).not_to include("expires")
  end

  it "counts one turn, zero spend with no usage, and names a bound row" do
    expect(words.row(person, usage(turns: 1), now)[:sub]).to include("1 turn ·")
    expect(words.row(person, nil, now)[:sub]).to start_with("$0.00 of $2.00 · 0 turns")
    expect(words.row(person(identity: "alex@corp.example"), usage, now)[:sub]).to end_with("bound to alex@corp.example")
    expect(words.row(person, usage, now)[:sub]).not_to include("bound to")
  end

  it "says in the link's note whose it is, shown once, for whom and where it opens" do
    expect(words.link_note("Alex", identity: "alex@corp.example"))
      .to include("shown once").and include("It opens this session only, for alex@corp.example only.")
    expect(words.link_note("Alex", local_only: true)).to end_with("the link opens on this machine only.")
    expect(words.link_note("Alex")).not_to include("this machine")
  end

  it "says what a participant's turn does in the empty list" do
    expect(words::EMPTY).to include("their turns act with this session's tools under your guardrails, and their asks come to you")
    expect(words::EMPTY).not_to match(/read-only|review/)
  end

  it "asks before a revoke, which can't be undone" do
    expect(words.revoke_confirm("Alex")).to start_with("Revoke Alex's link?").and include("can't be undone")
  end

  it "says money with two decimals" do
    expect(words.money(2)).to eq("$2.00")
    expect(words.money(2.5)).to eq("$2.50")
  end
end
