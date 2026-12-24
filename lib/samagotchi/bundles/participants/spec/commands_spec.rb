# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The participants bundle's /share and /participants (commands.rb) on the
# kit: each typed line and each form's values → the calls on ctx.grants'
# double and the reply (rows, actions, secret, warning). Their names are
# core's fallbacks too: the bundle's commands take their place.
RSpec.describe "The participants bundle's commands", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:bundle) { load_bundle(bundle_dir) }
  let(:grants) { bundle.recorder.grants }
  let(:link) { Samagotchi::Testing::GrantsDouble::LINK }

  def error_of
    yield
    raise "no error"
  rescue Samagotchi::Plugin::CommandError, ArgumentError => e # ArgumentError: core's own check of a field
    [e.message, e.field]
  end

  def action(reply, label, row: nil) = reply.actions.find { |item| item[:label] == label && item[:row] == row }

  describe "the fallbacks' names" do
    it "are the bundle's private commands, with their fields" do
      share = bundle.commands.lookup("/share Alex")
      expect([share.source, share.private_command, share.fallback]).to eq(["participants", true, nil])
      expect(share.params.names).to eq(%w[name expires cap identity])
      expect(bundle.commands.entries.count { |entry| entry.name == "/participants" }).to eq(1)
      expect(bundle.commands.listing.map { |item| item[:name] }).to include("/share", "/participants")
      expect(bundle.commands.completions(:attached)).to include("/share", "/participants")
    end

    it "builds /share usage from the real declaration without spaced placeholders" do
      params = bundle.commands.lookup("/share").params
      usage = params.usage("/share")

      expect(usage).to eq("/share NAME [--expires TEXT] [--cap 2] [--identity IDENTITY]")
      expect(usage.scan(/\[--\S+ [^\]]+\]/).map { |option| option[/\A\[--[^ ]+ (.*)\]\z/, 1] })
        .to all(be_a(String))
      usage.scan(/\[--\S+ ([^\]]+)\]/).flatten.each { |value| expect(value).not_to include(" ") }
    end
  end

  describe "/share" do
    it "runs typed in any case, its words after the name as typed" do
      bundle.command("/SHARE Alex --cap 2")
      bundle.command("/Participants revoke")

      expect(grants.calls).to eq([[:invite, { name: "Alex", ttl: nil, cap: 2, identity: nil }], [:revoke, nil]])
    end

    it "invites the typed name with its expiry and cap, and answers the panel with the link shown once" do
      reply = bundle.command("/share Alex Smith --expires 3d --cap 2")

      expect(grants.calls).to eq([[:invite, { name: "Alex Smith", ttl: 3 * 24 * 3600, cap: 2, identity: nil }]])
      expect(reply.secret).to eq(text: link, label: "Alex Smith's link", qr: true,
                                 note: "Alex Smith's link: shown once (chi keeps only its digest). It opens this session only.")
      expect(reply.rows.map { |row| row.slice(:title, :note, :dot, :group) })
        .to eq([{ title: "Alex Smith", note: "seen never", dot: "off", group: nil }])
      expect(reply.warn).to start_with("test: a participant's turns act")
      expect(reply.body).to be_nil
      expect(action(reply, "Invite another")).to include(command: "/participants", private: true)
      expect(action(reply, "Invite")).to be_nil
    end

    it "takes no expiry when none is typed: the config's" do
      bundle.command("/share Alex")
      expect(grants.calls.last.last).to include(ttl: nil, cap: nil)
    end

    it "takes a form's values, the name from the email when none is given" do
      bundle.command("/share", values: { "identity" => "Kim@Corp.example", "expires" => "7d", "cap" => 1.5 })

      expect(grants.calls).to eq([[:invite, { name: "Kim", ttl: 7 * 24 * 3600, cap: 1.5, identity: "kim@corp.example" }]])
    end

    it "says the link opens on this machine only when it does, and whose account it is for" do
      grants.local_only = true
      reply = bundle.command("/share", values: { "name" => "Kim", "identity" => "kim@corp.example" })

      expect(reply.secret[:note]).to include("for kim@corp.example only.").and end_with("on this machine only.")
    end

    # Behind a proxy that names its users (the terms' identity header), a
    # typed /share with no --identity warns as chi share does.
    it "warns that a link with no identity isn't bound, where the proxy names its users" do
      grants.terms = { warning: "w", identity_header: "X-Email" }

      unbound = bundle.command("/share Alex").secret[:note]
      expect(unbound).to end_with("This link isn't bound to an account: anyone the proxy lets in who gets it can open it " \
                                  "(--identity EMAIL binds it to the email X-Email carries).")
      expect(bundle.command("/share Kim --identity kim@corp.example").secret[:note]).not_to include("isn't bound")
      grants.terms = { warning: "w", identity_header: nil }
      expect(bundle.command("/share Bo").secret[:note]).not_to include("isn't bound")
    end

    it "refuses with the field at fault, and invites no one" do
      expect(error_of { bundle.command("/share") }).to eq(["name: who the link is for", "name"])
      expect(error_of { bundle.command("/share Alex --cap lots") }.last).to eq("cap")
      expect(error_of { bundle.command("/share Alex --cap 5000") }).to eq(["cap: a cap is $0 to $1000", "cap"])
      expect(error_of { bundle.command("/share Alex --expires 3w") }.last).to eq("expires")
      expect(error_of { bundle.command("/share", values: { "name" => "A", "identity" => "not one" }) }.last).to eq("identity")
      expect(grants.calls).to eq([])
    end
  end

  describe "/participants" do
    let!(:alex) { grants.add(name: "Alex", last_used_at: Time.now - 30) }
    let!(:sam) { grants.add(name: "Sam", last_used_at: Time.now - 600) }

    before do
      grants.add(name: "Bo", state: "revoked", revoked_by: "owner")
      grants.usage = { alex => { turns: 3, cost: 2.0 } }
    end

    it "lists the active ones with Cap and Revoke, folds the ended, and opens the Invite form" do
      reply = bundle.command("/participants")

      expect(reply.title).to eq("Participants")
      expect(reply.rows.map { |row| row.values_at(:title, :note, :dot, :state, :group) })
        .to eq([["Alex", "here now", "on", "warn", nil], ["Sam", "seen 10 min ago", "off", nil, nil],
                ["Bo", "revoked (owner)", "off", nil, "Ended"]])
      expect(reply.rows.first[:sub]).to start_with("$2.00 of $2.00 · 3 turns · expires in 7 days")
      cap = action(reply, "Cap", row: 0)
      expect(cap).to include(command: "/participants", private: true, values: { "action" => "cap", "who" => alex })
      expect(cap[:ask].map { |field| field.values_at(:name, :label, :value) }).to eq([["dollars", "Cap $", 2.0]])
      revoke = action(reply, "Revoke", row: 1)
      expect(revoke).to include(values: { "action" => "revoke", "who" => sam }, confirm: start_with("Revoke Sam's link?"))
      expect(reply.actions.count { |item| item[:row] == 2 }).to eq(0)
      invite = action(reply, "Invite")
      expect(invite).to include(command: "/share", open: true, primary: true, private: true)
      expect(invite[:ask].map { |field| field[:name] }).to eq(%w[name expires cap])
      expect(invite[:ask].find { |field| field[:name] == "expires" }[:value]).to eq("7d")
      expect(reply.secret).to be_nil
    end

    it "asks for the account only where an email can bind a link" do
      grants.terms = { warning: "w", identity_header: "X-Email" }
      fields = action(bundle.command("/participants"), "Invite")[:ask]

      expect(fields.map { |field| field[:name] }).to eq(%w[name identity expires cap])
      expect(fields[1]).to include(input: "email", placeholder: "Their account (alex@example.com)")
      expect(fields[1][:help]).to start_with("Bound to their account")
    end

    it "says nobody yet with none active" do
      grants.revoke(nil)
      reply = bundle.command("/participants")
      expect(reply.body).to start_with("Nobody yet.")
      expect(reply.rows.map { |row| row[:group] }).to all(eq("Ended"))
    end

    it "caps and revokes from typed lines and from a form's values, then lists again" do
      reply = bundle.command("/participants cap #{alex} 5")
      expect(grants.calls.last).to eq([:cap, alex, 5])
      expect(reply.rows.first[:sub]).to start_with("$2.00 of $5.00")

      bundle.command("/participants", values: { "action" => "revoke", "who" => sam })
      expect(grants.calls.last).to eq([:revoke, sam])
      expect(bundle.command("/participants revoke").rows.map { |row| row[:group] }).to all(eq("Ended"))
      expect(grants.calls.last).to eq([:revoke, nil])
    end

    it "refuses a cap with no one or no dollars, and a bad id, naming the field" do
      expect(error_of { bundle.command("/participants cap") }.last).to eq("who")
      expect(error_of { bundle.command("/participants cap #{alex}") }.last).to eq("dollars")
      expect(error_of { bundle.command("/participants cap alex 5") }.last).to eq("who")
      expect(error_of { bundle.command("/participants drop") }.last).to eq("action")
    end

    it "keeps a reply within 50 rows: the active ones, then the newest ended" do
      60.times { |i| grants.add(name: "Old#{i}", state: "expired") }
      rows = bundle.command("/participants").rows

      expect(rows.size).to eq(50)
      expect(rows.first(2).map { |row| row[:title] }).to eq(%w[Alex Sam])
      expect(rows.last[:title]).to eq("Old59")
    end
  end

  # The panel's chip (ctx.panels, the manifest's share panel) and its
  # refresh: said by the panel's view and by the two hooks.
  describe "the chip" do
    let(:now) { Time.now }

    def words = bundle.panel_words["share"]

    it "says invite with nobody, the count, the names and a dot on until two minutes after the last seen" do
      bundle.command("/participants")
      expect(words).to include("label" => "participants · invite", "title" => "Invite someone into this session")
      expect(words).not_to have_key("dot")

      grants.add(name: "Alex", last_used_at: now - 30)
      bundle.command("/participants")
      expect(words).to include("label" => "1 participant", "title" => "Participants: Alex (here now: Alex). Open the list.")
      expect(Time.iso8601(words["dot_until"])).to be_within(1).of(now - 30 + 120)

      grants.add(name: "Bo")
      grants.add(name: "Old", state: "expired")
      bundle.command("/participants")
      expect(words).to include("label" => "2 participants")
      expect(words["title"]).to start_with("Participants: Alex, Bo (here now: Alex)")
    end

    it "draws a grey dot when nobody was ever seen" do
      grants.add(name: "Alex")
      bundle.command("/participants")
      expect(words).to include("dot" => "off")
      expect(words).not_to have_key("dot_until")
    end

    it "says its words and asks an open panel again on :participants_changed, and after a participant's turn only" do
      grants.add(name: "Alex")
      bundle.fire(:participants_changed, participants: [], joined: [], left: [])
      expect(words).to include("label" => "1 participant", "rev" => 1)

      bundle.fire(:after_turn, status: "completed")
      expect(words["rev"]).to eq(1)
      bundle.set(turn_author: "p:#{grants.rows.first[:id]}")
      bundle.fire(:after_turn, status: "completed")
      expect(words["rev"]).to eq(2)
      expect(grants.calls).to eq([])
    end
  end
end
