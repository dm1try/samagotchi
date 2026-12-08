# frozen_string_literal: true

# The participants bundle's words (manifest.yml plugin: parts:): what the
# owner's panel and terminal say of each participant, a Ruby port of chi
# web's participants_panel.js (rowModel, agoText, untilText, money, EMPTY,
# revokeConfirmText) and participants_reply.js (the link's note, the
# account field's help). Pure: times in, words out.
class Plugin
  module Words
    # Seen this recently: here now (the row's dot). Core's gate writes
    # last_used_at at most once a minute, so two minutes.
    HERE_SECONDS = 120
    DAY = 24 * 60 * 60
    HOUR = 60 * 60

    # The empty list's line.
    EMPTY = "Nobody yet. Invite someone to work with you here: their turns act with this session's tools under your " \
            "guardrails, and their asks come to you."

    # The account field's help (behind an auth proxy that names the
    # signed-in user).
    BIND_NOTE = "Bound to their account, the link opens only for them, signed in through the proxy. " \
                "Without one, anyone the proxy lets in who gets the link can open it."

    # The Invite's expiry choices; the form starts at 7 days.
    EXPIRES = { "1d" => "1 day", "3d" => "3 days", "7d" => "7 days", "30d" => "30 days" }.freeze
    DEFAULT_EXPIRES = "7d"

    module_function

    # "in 6 days", "in 3 hours", "in 12 minutes", "ended"; "" for none.
    def until_text(time, now)
      return "" if time.nil?

      left = time - now
      return "ended" if left <= 0
      return "in #{(left / DAY).round} days" if left >= 2 * DAY
      return "in #{(left / HOUR).floor} hours" if left >= 2 * HOUR

      "in #{[1, (left / 60).round].max} minutes"
    end

    # "just now", "5 min ago", "3 h ago", "2 days ago", "never".
    def ago_text(time, now)
      return "never" if time.nil?

      ago = [0, now - time].max
      return "just now" if ago < 60
      return "#{(ago / 60).floor} min ago" if ago < HOUR
      return "#{(ago / HOUR).floor} h ago" if ago < DAY

      "#{(ago / DAY).floor} days ago"
    end

    def money(dollars) = format("$%.2f", dollars.to_f)

    # Whether +person+ (a ctx.grants.list participant) was seen in the
    # last HERE_SECONDS.
    def here?(person, now)
      person.active? && !person.last_used_at.nil? && now - person.last_used_at < HERE_SECONDS
    end

    # The few words after a name: here now, when seen, or how it ended.
    def state(person, now)
      return here?(person, now) ? "here now" : "seen #{ago_text(person.last_used_at, now)}" if person.active?

      case person.state
      when :expired then "expired"
      when :outdated then "ended (older link)"
      else "revoked#{" (#{person.revoked_by})" if person.revoked_by}"
      end
    end

    # Whether they spent their cap.
    def cap_reached?(person, spent) = person.active? && person.cap.positive? && spent >= person.cap

    # One participant's row in the reply: the name, the state, the line
    # under it (spend of cap · turns · expires · bound to), the dot, the
    # warning look at the cap, and the ended ones folded.
    # @param usage [Hash, nil] {turns:, cost:} (ctx.grants.usage's)
    def row(person, usage, now)
      spent = usage ? usage[:cost].to_f : 0.0
      turns = usage ? usage[:turns].to_i : 0
      sub = ["#{money(spent)} of #{money(person.cap)}", "#{turns} turn#{"s" unless turns == 1}",
             person.active? ? "expires #{until_text(person.expires_at, now)}" : "",
             person.identity ? "bound to #{person.identity}" : ""].reject(&:empty?).join(" · ")
      { title: person.name, note: state(person, now), sub: sub, dot: here?(person, now) ? :on : :off,
        state: (:warn if cap_reached?(person, spent)), group: ("Ended" unless person.active?) }
    end

    # The chip's tooltip with someone invited (+active+, the active ones):
    # their names, and who is here now.
    def tooltip(active, now)
      here = active.select { |person| here?(person, now) }.map(&:name)
      "Participants: #{active.map(&:name).join(", ")}#{" (here now: #{here.join(", ")})" unless here.empty?}. Open the list."
    end

    # What Revoke asks first: it can't be undone (chi keeps only the
    # link's digest), as a delete asks.
    def revoke_confirm(name)
      "Revoke #{name}'s link? Their page and stream stop and their queued comments are dropped. This can't be " \
        "undone: a new invite gives a new link."
    end

    # The link's note: whose, shown once, where it opens; behind a proxy
    # with an identity header (+unbound_header+) and no identity given,
    # that anyone the proxy lets in can open it (chi share's warning).
    def link_note(name, identity: nil, local_only: false, unbound_header: nil)
      "#{name}'s link: shown once (chi keeps only its digest). It opens this session only" \
        "#{", for #{identity} only" if identity}." \
        "#{" This chi web has no LAN address: the link opens on this machine only." if local_only}" \
        "#{" #{format(UNBOUND, header: unbound_header)}" if unbound_header}"
    end

    UNBOUND = "This link isn't bound to an account: anyone the proxy lets in who gets it can open it " \
              "(--identity EMAIL binds it to the email %<header>s carries)."
  end
end
