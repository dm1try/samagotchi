# frozen_string_literal: true

require "time"
require "uri"
require_relative "../asker_link"
require_relative "../grants"
require_relative "../commands/params"

module Samagotchi
  module Plugin
    # ctx.grants (docs/plugins.md, Grants): core's grants for the command's
    # session, as the participants bundle's /share and /participants use
    # them. A thin front of ParticipantGrants, which chi share and chi web's
    # routes call too: the same store, the same checks, the same words.
    # list, usage, terms, invite, set_cap, revoke; each value is checked
    # by the store's own rule (Grants.parse_ttl, Grants.cap?,
    # Grants.clean_identity, Grants.clean_name, Grants::ID_RE) and every
    # refusal is a CommandError in the store's words, with the argument at
    # fault as its field (name, expires, cap, identity, id).
    #
    # The link an invite makes is built from the asker's chi web
    # (AskerLink.current: chi web's facts for a held command it relayed,
    # else this machine's, as chi share has them), read at each call:
    # one Context serves several private runs at once. A link or a token
    # never shows in #inspect. invite, set_cap and revoke run only in a
    # private command's handler (#only_private); the reading words anywhere.
    class SessionGrants
      # One participant as ctx.grants.list gives them: +state+ :active,
      # :revoked, :expired or :outdated; +cap+ dollars; the times are Time
      # (nil for none); +revoked_by+ "owner" or "participant" when revoked;
      # +identity+ the email the link is bound to.
      Participant = Data.define(:id, :name, :state, :cap, :expires_at, :last_used_at, :revoked_by, :identity) do
        def active? = state == :active

        # From a grant's public form (Grants::Grant#public_h).
        def self.from_h(hash)
          hash = hash.transform_keys(&:to_sym)
          new(id: hash[:id].to_s, name: hash[:name].to_s, state: hash[:state].to_s.to_sym, cap: hash[:cap].to_f,
              expires_at: SessionGrants.time(hash[:expires_at]), last_used_at: SessionGrants.time(hash[:last_used_at]),
              revoked_by: hash[:revoked_by], identity: hash[:identity])
        end
      end

      # A new invite: the participant (+grant+, a Participant), the +link+
      # they open (shown once: only the asker's answer carries it), and
      # whether it opens on this machine only (no public URL, no LAN
      # address). #inspect shows no link.
      Invite = Data.define(:grant, :link, :local_only) do
        def local_only? = local_only
        def inspect = "#<Invite #{grant.id}>"
        alias_method :to_s, :inspect
      end

      # What inviting means here now: +warning+ (what a participant's turns
      # do, or why no one can be invited until a restart) and
      # +identity_header+ (the asker's chi web names the signed-in user in
      # it: an invite may be bound to an email; nil without).
      Terms = Data.define(:warning, :identity_header)

      # @param bundle [String]
      # @param backend [#call] → the session's grants (Store; the test
      #   kit's double), nil with no session yet
      def initialize(bundle, backend)
        @bundle = bundle.to_s
        @backend = backend
      end

      def inspect = "#<#{self.class.name} bundle=#{@bundle}>"

      # The session's participants, in every state (one small file read).
      # @return [Array<Participant>]
      def list = refusing { backend.list.map { |row| Participant.from_h(row).freeze }.freeze }

      # What each spent and how many turns they ran (the session's whole
      # analytics file: for a panel's view, not a chip).
      # @return [Hash{String => Hash}] id => {turns:, cost:}, frozen
      def usage
        refusing do
          backend.usage.to_h { |id, row| [id.to_s, { turns: row[:turns].to_i, cost: row[:cost].to_f }.freeze] }.freeze
        end
      end

      # @return [Terms]
      def terms = refusing { Terms.new(**backend.terms.slice(:warning, :identity_header)) }

      # Invites +name+ into the session.
      # @param expires [String, nil] Nh or Nd, 1h to 30d; nil: the config's
      #   (web.participants.expires)
      # @param cap [Numeric, nil] dollars, 0 to 1000; nil: the config's
      # @param identity [String, nil] an email to bind the link to (only
      #   behind an auth proxy that names the user: Terms#identity_header)
      # @return [Invite]
      # @raise [CommandError]
      def invite(name:, expires: nil, cap: nil, identity: nil)
        only_private(:invite)
        name = check(:name) { Grants.clean_name(name) }
        ttl = Grants.parse_ttl(expires)
        raise CommandError.new("expires: Nh or Nd, 1h to 30d (e.g. 3d)", field: "expires") if ttl == false

        check_cap(cap) unless cap.nil?
        identity = nil if identity.is_a?(String) && identity.strip.empty?
        identity = check(:identity) { Grants.clean_identity(identity) } unless identity.nil?
        refusing do
          made = backend.invite(name: name, ttl: ttl, cap: cap, identity: identity)
          Invite.new(grant: Participant.from_h(made[:grant]).freeze, link: made[:link], local_only: made[:local_only] == true)
        end
      end

      # Sets active participant +id+'s cap, from their next turn on.
      # @return [Participant]
      # @raise [CommandError]
      def set_cap(id, dollars)
        only_private(:set_cap)
        check_id(id)
        check_cap(dollars)
        refusing { Participant.from_h(backend.cap(id, dollars)).freeze }
      end

      # Ends participant +id+'s link (nil: every participant's), as the
      # owner.
      # @return [Array<Participant>] the ones it revoked
      # @raise [CommandError]
      def revoke(id = nil)
        only_private(:revoke)
        check_id(id) unless id.nil?
        refusing { backend.revoke(id).map { |row| Participant.from_h(row).freeze }.freeze }
      end

      # +value+ (an ISO 8601 string, a Time) as a Time, nil for none.
      def self.time(value)
        return nil if value.nil? || value == ""
        return value if value.is_a?(Time)

        Time.iso8601(value.to_s)
      rescue ArgumentError
        nil
      end

      private

      # The gate (decision l): invite, set_cap and revoke run only in a
      # private command's handler (Plugin.in_private_command?), where an
      # invite's link has its one right place, the asker's answer. Elsewhere
      # (a tool, a hook, a public command) refused first, nothing written.
      def only_private(word)
        return if Plugin.in_private_command?

        raise CommandError, "ctx.grants.#{word} runs only in a private command (chi.command … private: true)"
      end

      def backend
        @backend.call or raise CommandError, "no session yet"
      end

      def check_id(id)
        return if id.is_a?(String) && Grants::ID_RE.match?(id)

        raise CommandError.new("who: not a participant id (p_ and 8 hex): #{id.to_s[0, 40]}", field: "who")
      end

      def check_cap(dollars)
        raise CommandError.new("cap: #{Grants::CAP_RANGE}", field: "cap") unless Grants.cap?(dollars)
      end

      # The block's value; a store refusal of +field+'s value as its error.
      def check(field)
        yield
      rescue Grants::Invalid => e
        raise CommandError.new("#{field}: #{e.message}", field: field.to_s)
      end

      # The store's refusals in its own words (one message per condition).
      def refusing
        yield
      rescue Grants::Unbindable => e
        raise CommandError.new("identity: #{e.message}", field: "identity")
      rescue Grants::Invalid, Grants::Unwritable => e
        raise CommandError, e.message
      end

      # The session's grants in core's store (Engine#session_grants): a
      # ParticipantGrants per call, with the asker's link inputs.
      class Store
        # @param session_id [String]
        # @param state_dir [String] the sessions' state dir
        # @param local [#call, nil] → this machine's SessionAccess (its
        #   asker_link), for an ask no chi web relayed
        def initialize(session_id, state_dir:, local: nil)
          @session_id = session_id
          @state_dir = state_dir
          @local = local
        end

        def inspect = "#<#{self.class.name} #{@session_id[0, 8]}>"

        def list = now { |ops, time| ops.list(@session_id).map { |grant| grant.public_h(time) } }

        def usage = operations.usage(@session_id)

        # The asker's identity header (a link may be bound to an email).
        def terms
          { warning: operations.terms(@session_id).warning, identity_header: asker.public_url&.identity_header }
        rescue Session::NotFound => e
          raise CommandError, e.message
        end

        # @return [Hash] {grant: public_h, link:, local_only:}
        def invite(name:, ttl:, cap:, identity:)
          found = nil
          from = asker { |web| found = web }
          ops = operations(from)
          made = ops.invite(@session_id, name: name, base: from.base, ttl: ttl, cap: cap, identity: identity)
          { grant: made.grant.public_h(ops.grants.now), link: made.link,
            local_only: from.public_url.nil? && local_only?(from, found, made.link) }
        rescue ParticipantGrants::Refused, Session::NotFound => e
          raise CommandError, e.message
        end

        def cap(id, dollars) = now { |ops, time| ops.cap(@session_id, id, dollars).public_h(time) }

        def revoke(id) = now { |ops, time| ops.revoke(@session_id, id: id, by: "owner").map { |grant| grant.public_h(time) } }

        private

        def now
          ops = operations
          yield ops, ops.grants.now
        end

        # Here, not at the top: ParticipantGrants loads chi web's link
        # codes, which a worker loads only when a command asks
        # (spec/core_without_web_spec.rb).
        def operations(asker = nil)
          require_relative "../participant_grants"
          ParticipantGrants.new(Grants.new(Grants.path(state_dir: @state_dir)), state_dir: @state_dir,
                                                                                public_url: asker&.public_url)
        end

        # The running command's asker (chi web's facts), else this
        # machine's (yielding the local chi web it probes for a link).
        def asker(&found)
          AskerLink.current(fallback: lambda {
            require_relative "../session_access/local"
            (@local&.call || SessionAccess::Local.new(state_dir: @state_dir)).asker_link(&found)
          })
        end

        # Whether a link with no public URL opens here only: chi web says
        # it has no LAN address, this machine's chi web has none, or the
        # link's host is a loopback one.
        def local_only?(asker, found, link)
          return asker.facts["lan"] == false if asker.facts.key?("lan") && !asker.facts["lan"].nil?
          return found.ip.nil? if found

          host = URI.parse(link.to_s).host.to_s
          host == "localhost" || host.start_with?("127.") || host == "::1" || host == "[::1]"
        rescue URI::InvalidURIError
          true
        end
      end
    end
  end
end
