# frozen_string_literal: true

require_relative "../session_access"
require_relative "../participant_grants"
require_relative "../grants"
require_relative "../owner_lock"
require_relative "../log"

module Samagotchi
  module SessionAccess
    # SessionAccess::Local's participants (chi share): the twins of
    # Remote's (chi web's owner's routes), each a thin caller of this
    # machine's ParticipantGrants, and the start an invite makes
    # (#start_for_invite, chi web's invite route's too). Uses the Local's
    # participant_grants, grants, configured_public_url, local_web,
    # session_dir and wake.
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
      # A session with no worker is started once the grant is made
      # (#start_for_invite): every refusal comes first and starts nothing.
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
                       warning: invite.terms.warning, starting: start_for_invite(id))
      rescue ParticipantGrants::Refused => e
        raise Refused.new(e.message, code: e.code)
      rescue Grants::Invalid => e
        raise BadRequest.new(e.message, code: "invalid_participant")
      end

      # How long an invite waits for the worker it started: chi --attach's
      # (TerminalUI::AttachLauncher::BRIDGE_WAIT, chi web's WAKE_MAX_WAIT).
      INVITE_START_WAIT = 10.0

      # Starts session +id+ after an invite made its grant (chi share
      # --name, chi web's POST …/participants): a state-changing action
      # runs the session. Only once the grant is made, so every refusal
      # of the invite (an archived session, no participants bundle, a bad
      # name, a worker too old) starts nothing. A start never takes the
      # link back, so it never raises: a session that runs already is left
      # as is (a live worker, a leaving one: its own leave decides), and so
      # is one a terminal runs itself (a chi scratch session, a one-turn
      # chi run: OwnedByTUI) or a newer chi's worker (worker_newer).
      # @return [Boolean] true: started, its worker not up in
      #   INVITE_START_WAIT seconds (the caller says so once)
      def start_for_invite(id)
        return false if OwnerLock.owner(session_dir(id))&.leaving?

        wake(id, wait: INVITE_START_WAIT).sidecar.nil?
      rescue Refused, SessionManager::OwnedByTUI
        false
      rescue StandardError => e
        # A spawn that failed: the link stands; the late line's words
        # (LaunchMode::BRIDGE_LATE) point at chi home doctor.
        Log.exception(:worker, "invite_start_failed", e, sid: id)
        true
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
