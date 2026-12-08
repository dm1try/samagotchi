# frozen_string_literal: true

# The participants bundle's commands (manifest.yml plugin: parts:; plugin.rb
# registers them): /share invites someone into the session, /participants
# lists its participants and caps or revokes one. Both are private (only
# the screen that asked gets the answer: the link is in it) and answer
# with the panel, a reply: a row per participant with Cap and Revoke, the
# warning, and the Invite form or the link it just made. Core keeps the
# grants, the gate and the link (ctx.grants); this is the words and the
# layout.
#
#   /share NAME [--expires 3d] [--cap 2] [--identity EMAIL]
#   /participants                       the list
#   /participants revoke [P]            end P's link (no P: every one's)
#   /participants cap P DOLLARS         P's new cap
class Plugin
  module Commands
    SHARE = {
      name: { rest: true, max: 64, placeholder: "Who (Alex)", description: "who the link is for" },
      # No default: a typed /share takes the config's (web.participants.expires); the form starts at 7 days.
      expires: { choices: Words::EXPIRES, label: "Expires", description: "Nh or Nd, 1h to 30d" },
      cap: { type: "number", label: "Cap $", placeholder: "2", description: "dollars their turns may cost you" },
      identity: { placeholder: "Their account (alex@example.com)", help: Words::BIND_NOTE, input: "email",
                  description: "an email: the link opens only for that account (behind an auth proxy)" }
    }.freeze
    PARTICIPANTS = {
      action: { enum: %w[list cap revoke], default: "list" },
      who: { description: "a participant's id (p_…)" },
      dollars: { type: "number", label: "Cap $" }
    }.freeze
    # A reply holds at most this many rows (Plugin::Reply): the active
    # ones first, then the newest ended.
    MAX_ROWS = 50
    # The manifest's panel (view: /participants) whose chip ctx.panels says.
    PANEL = "share"

    module_function

    def register(chi)
      chi.command "/share", "invite someone into this session", private: true, params: SHARE do |values, ctx|
        share(values, ctx)
      end
      chi.command "/participants", "list this session's participants, cap or revoke one", private: true,
                                                                                         params: PARTICIPANTS do |values, ctx|
        participants(values, ctx)
      end
    end

    def share(values, ctx)
      # Today's default: the email's first part.
      name = values["name"] || values["identity"].to_s[/\A[^@]+/]
      raise Samagotchi::Plugin::CommandError.new("name: who the link is for", field: "name") if name.to_s.strip.empty?

      invite = ctx.grants.invite(name: name, expires: values["expires"], cap: values["cap"], identity: values["identity"])
      panel(ctx, invite: invite)
    end

    def participants(values, ctx)
      case values["action"]
      when "cap"
        who = values["who"] or raise Samagotchi::Plugin::CommandError.new("who: whose cap (/participants lists them)", field: "who")
        dollars = values["dollars"]
        raise Samagotchi::Plugin::CommandError.new("dollars: how many dollars, like 2 or 2.50", field: "dollars") if dollars.nil?

        ctx.grants.set_cap(who, dollars)
      when "revoke" then ctx.grants.revoke(values["who"])
      end
      panel(ctx)
    end

    # The panel: the list (with each one's spend and turns), the warning,
    # and the Invite form, or with +invite+ its link shown once.
    def panel(ctx, invite: nil, now: Time.now)
      people = ctx.grants.list
      usage = ctx.grants.usage
      terms = ctx.grants.terms
      chip(ctx, people, now: now)
      active = people.select(&:active?).first(MAX_ROWS)
      shown = active + people.reject(&:active?).last(MAX_ROWS - active.size)
      ctx.reply(title: "Participants", body: (Words::EMPTY if active.empty?), warn: terms.warning,
                rows: shown.map { |person| Words.row(person, usage[person.id], now) },
                actions: row_actions(active) + [invite ? invite_another : invite_form(terms)],
                secret: invite && secret(invite, terms))
    end

    # The chip's words (ctx.panels, the manifest's share panel): with nobody
    # invited "participants · invite", else the count, the names in its
    # tooltip, and a dot on until the last one seen plus HERE_SECONDS (it
    # fades by itself). One small read: no spend here.
    def chip(ctx, people = ctx.grants.list, now: Time.now)
      active = people.select(&:active?)
      return ctx.panels.set(PANEL, label: "participants · invite", title: "Invite someone into this session") if active.empty?

      seen = active.filter_map(&:last_used_at).max
      ctx.panels.set(PANEL, label: "#{active.size} participant#{"s" unless active.size == 1}", title: Words.tooltip(active, now),
                            dot: seen ? seen + Words::HERE_SECONDS : :off)
    end

    # A change made elsewhere (chi share, an expiry), a worker's first look,
    # a participant's turn (their spend, "here now"): the chip's words again,
    # and an open panel asks its view again.
    def changed(ctx)
      chip(ctx)
      ctx.panels.refresh(PANEL)
    end

    # Cap (asks the dollars, the current cap filled in) and Revoke (asks
    # first) on each active row.
    def row_actions(active)
      active.each_with_index.flat_map do |person, row|
        [{ label: "Cap", row: row, command: "/participants", values: { action: "cap", who: person.id, dollars: person.cap },
           ask: ["dollars"] },
         { label: "Revoke", row: row, command: "/participants", values: { action: "revoke", who: person.id },
           confirm: Words.revoke_confirm(person.name) }]
      end
    end

    # The Invite form, open: the account field only where an email can
    # bind a link (an auth proxy that names the user).
    def invite_form(terms)
      fields = terms.identity_header ? %w[name identity expires cap] : %w[name expires cap]
      { label: "Invite", command: "/share", ask: fields, values: { expires: Words::DEFAULT_EXPIRES }, open: true, primary: true }
    end

    def invite_another = { label: "Invite another", command: "/participants" }

    def secret(invite, terms)
      grant = invite.grant
      { text: invite.link, label: "#{grant.name}'s link", qr: true,
        note: Words.link_note(grant.name, identity: grant.identity, local_only: invite.local_only?,
                              unbound_header: (terms.identity_header unless grant.identity)) }
    end
  end
end
