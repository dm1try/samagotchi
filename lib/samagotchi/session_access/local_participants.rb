# frozen_string_literal: true

require_relative "../session_access"
require_relative "../participant_grants"
require_relative "../grants"

module Samagotchi
  module SessionAccess
    # SessionAccess::Local's participants (chi share): the twins of
    # Remote's (chi web's owner's routes), each a thin caller of this
    # machine's ParticipantGrants. Uses the Local's participant_grants,
    # grants, configured_public_url and local_web.
    module LocalParticipants
      # Remote's: through this machine's grants store, as chi web would
      # (ParticipantGrants, as its routes).
      # @return [Array<ParticipantView>]
      def participants(id = nil)
        participant_grants.list(id).map { |grant| ParticipantView.from_h(grant.public_h(grants.now)) }
      end

      # The link names this machine's chi web: web.public_url from this
      # machine's config (never what the port answers) when it is set, or
      # the one a running chi web --tunnel recorded (the code in the
      # fragment, as chi web's own invite), else its LAN address
      # and port when one runs on the LAN (the port it recorded, else
      # web.port), else 127.0.0.1 (+lan+ false: the link opens on this
      # machine only).
      # A grant bound to +identity+ needs that public_url with an identity
      # header (Participants.invite).
      # @return [Invitation]
      # @raise [ArgumentError] no such session
      # @raise [BadRequest] a bad name, ttl or identity, an archived
      #   session, an identity with no proxy to check it
      def invite(id, name:, ttl: nil, cap: nil, identity: nil)
        # No link without the participants bundle, nor while the live
        # worker would refuse every turn of theirs (ParticipantGrants::Refused).
        # The local chi web is probed only for a link without public_url,
        # once the grant is issued.
        web = nil
        asker = asker_link { |found| web = found }
        public_url = asker.public_url
        invite = participant_grants(public_url: public_url).invite(id, name: name, ttl: ttl, cap: cap,
                                                                       identity: identity, base: asker.base)
        Invitation.new(participant: ParticipantView.from_h(invite.grant.public_h(grants.now)), token: invite.token,
                       link: invite.link, lan: !public_url.nil? || !web.ip.nil?,
                       warning: invite.terms.warning)
      rescue ParticipantGrants::Refused => e
        raise Refused.new(e.message, code: e.code)
      rescue Grants::Invalid => e
        raise BadRequest.new(e.message, code: "invalid_participant")
      end

      # The header this machine's chi web names the signed-in user in (a
      # link can be bound to an email: chi share --identity), nil when it
      # has no such proxy: config's web.public_url with
      # web.proxy.identity_header, or a running chi web --tunnel's.
      # @return [String, nil]
      def identity_header = configured_public_url&.identity_header

      # Where a link made on this machine points (AskerLink.this_machine;
      # yields the LocalWeb probed): chi share's, and a terminal's private ask.
      # @return [AskerLink]
      def asker_link(&) = AskerLink.this_machine(configured_public_url, -> { local_web }, &)

      # Transition hold: none (a removal; a continue's archive ends every grant).
      # @return [Array<ParticipantView>] the ones it revoked
      def revoke_participants(id = nil, participant: nil)
        participant_grants.revoke(id, id: participant)
                          .map { |grant| ParticipantView.from_h(grant.public_h(grants.now)) }
      end

      # @return [ParticipantView] the participant with their new cap
      # @raise [BadRequest] a cap out of range, or no such active participant
      def set_participant_cap(id, participant:, cap:)
        # No such active participant: Grants::Invalid, Participants.no_participant's words.
        grant = participant_grants.cap(id, participant, cap)
        ParticipantView.from_h(grant.public_h(grants.now))
      rescue Grants::Invalid => e
        raise BadRequest.new(e.message, code: "invalid_participant")
      end
    end
  end
end
