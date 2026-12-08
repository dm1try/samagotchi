# frozen_string_literal: true

require "time"
require_relative "grants"
require_relative "participants"
require_relative "session"
require_relative "session_metrics"
require_relative "share_terms"
require_relative "speaker"
require_relative "web/link_codes"

module Samagotchi
  # The owner's operations on a session's participants, in one place:
  # list, terms, invite, cap and revoke, and the link an invite prints.
  # Its callers keep their own output and errors: chi web's routes
  # (Web::ParticipantsAdmin: HTTP codes, spend, identity_header,
  # link_base, qr_svg) and chi share (SessionAccess::Local: ParticipantViews,
  # BadRequest/Refused). The lock, the archive check, the grant, the
  # sidecar and the audit line stay in Participants; tokens and digests in
  # Grants. See docs/internals/participants.md (The owner's operations).
  class ParticipantGrants
    # An invite refused by ShareTerms (no participants bundle, a worker too
    # old, one that doesn't serve the participant audience): its words and
    # code, and the terms read.
    class Refused < StandardError
      attr_reader :terms

      def initialize(terms)
        @terms = terms
        super(terms.refusal)
      end

      def code = terms.code
    end

    # A new grant, its token (shown once) and the link it opens with, and
    # the terms read for it (their +warning+). Neither the token nor the
    # link shows in #inspect.
    Invite = Data.define(:grant, :token, :link, :terms) do
      def inspect = "#<Invite #{grant.id}>"
      alias_method :to_s, :inspect
    end

    attr_reader :grants

    # @param grants [Grants] the store
    # @param state_dir [String] the sessions' state dir
    # @param public_url [Web::PublicUrl, nil] the asker's chi web's public
    #   URL (chi web's own, or this machine's config / a running tunnel's
    #   for chi share): a grant may be bound to an identity only with its
    #   identity header, and the link is that URL with a one-time code
    # @param link_codes [Web::LinkCodes, nil] where that code is kept (nil:
    #   the store's, Web::LinkCodes.for_grants, read when a link needs one)
    def initialize(grants, state_dir:, public_url: nil, link_codes: nil)
      @grants = grants
      @state_dir = state_dir
      @public_url = public_url
      @link_codes = link_codes
    end

    # @return [Array<Grants::Grant>] one session's grants (nil: every
    #   one's), in every state
    def list(session_id = nil) = @grants.list(session_id: session_id)

    # What each of +session_id+'s participants spent and how many turns
    # they ran, from its saved analytics (SessionMetrics.saved_by_author:
    # the whole file, so a panel's view reads it, never a chip): zeros for
    # one with none.
    # @return [Hash{String => Hash}] grant id => {turns:, cost:}
    def usage(session_id)
      rows = SessionMetrics.saved_by_author(Session.session_dir(session_id, state_dir: @state_dir))
      list(session_id).to_h do |grant|
        row = rows[Speaker.author_for(grant.id)] || { turns: 0, cost: 0.0 }
        [grant.id, { turns: row[:turns], cost: row[:cost] }]
      end
    end

    # What inviting to +session_id+ means now (ShareTerms.of: one read of
    # its live worker).
    # @return [ShareTerms]
    # @raise [Session::NotFound] no such session
    def terms(session_id) = ShareTerms.of(Session.load(session_id, state_dir: @state_dir), state_dir: @state_dir)

    # Invites +name+ to +session_id+ (Participants.invite) once the terms
    # allow it, and builds their link.
    # +base+, where the asker reaches chi web ("http://192.168.1.5:4567/"),
    # or a callable that gives it, called only when there is no public URL
    # and after the grant is issued (chi share's probes the local chi web).
    # @return [Invite]
    # @raise [Refused] the terms refuse any invite
    # @raise [Grants::Invalid] bad values, an archived session, a
    #   transition holding it (Unbindable: an identity with no proxy)
    # @raise [Grants::Unwritable] a store chi won't write
    # @raise [Session::NotFound] no such session
    def invite(session_id, name:, base:, ttl: nil, cap: nil, identity: nil)
      terms = terms(session_id)
      raise Refused, terms if terms.refusal

      issued = Participants.invite(@grants, session_id: session_id, name: name, ttl: ttl, cap: cap,
                                            identity: identity, public_url: @public_url, state_dir: @state_dir)
      Invite.new(grant: issued.grant, token: issued.token, link: link(session_id, issued, base), terms: terms)
    end

    # Sets active participant +id+'s cap on +session_id+, in dollars.
    # @return [Grants::Grant] the participant with their new cap
    # @raise [Grants::Invalid] a cap out of range, or no such active
    #   participant (Participants.no_participant's words)
    def cap(session_id, id, dollars)
      grant = Participants.set_cap(@grants, session_id: session_id, id: id, cap: dollars, state_dir: @state_dir)
      raise Grants::Invalid, Participants.no_participant(id, session_id) unless grant

      grant
    end

    # Revokes participant +id+ (nil: every one) of +session_id+ (nil: of
    # every session).
    # @return [Array<Grants::Grant>] the grants it revoked
    def revoke(session_id = nil, id: nil, by: "owner")
      Participants.revoke(@grants, session_id: session_id, id: id, by: by, state_dir: @state_dir)
    end

    private

    # The link a participant opens: the public URL with a one-time code for
    # the token (until the grant expires), else +base+ with the token in
    # the query (traded for the cookie) and the session in the fragment.
    def link(session_id, issued, base)
      return @public_url.link(link_code(issued), "s=#{session_id}") if @public_url

      base = base.call if base.respond_to?(:call)
      "#{base}?token=#{issued.token}#s=#{session_id}"
    end

    def link_code(issued)
      ttl = [Time.iso8601(issued.grant.expires_at) - @grants.now, 1].max
      (@link_codes || Web::LinkCodes.for_grants(@grants.path)).issue(kind: :grant, token: issued.token, ttl: ttl)
    end
  end
end
