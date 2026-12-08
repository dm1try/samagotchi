# frozen_string_literal: true

require_relative "delivery"
require_relative "installed_bundles"
require_relative "worker_link"
require_relative "web/principal"

module Samagotchi
  # What inviting a participant to a session now means (chi share, the
  # web's Invite, ctx-free: ParticipantGrants asks it for
  # SessionAccess::Local and Web::ParticipantsAdmin): their turns act in it under the owner's rules (every
  # grant's turns are pair turns), +warning+ the sentence that says
  # so, and +refusal+ (nil when an invite may go ahead) while the session's
  # live worker predates this chi's invites (Delivery::PARTICIPANT_ROLE_FEATURE)
  # or doesn't serve the participant audience: it would refuse every turn
  # of theirs, so no link is issued until it restarts. One read of the live
  # worker for both. Before it, whether sharing is on
  # at all on this machine (.installed?: the participants bundle, which
  # draws the participant audience): without it no link is issued
  # (NOT_INSTALLED_REFUSAL). +code+ names the refusal (nil with none).
  ShareTerms = Data.define(:warning, :refusal, :code) do
    def initialize(warning:, refusal: nil, code: nil) = super

    # @param session [Session]
    # @param state_dir [String, nil] the sessions' state dir (nil: the default)
    # @return [ShareTerms]
    def self.of(session, state_dir: nil)
      return new(warning: self::NOT_INSTALLED_REFUSAL, refusal: self::NOT_INSTALLED_REFUSAL, code: self::NOT_INSTALLED) unless installed?

      id = session.id[0, 8]
      link = WorkerLink.live(session.id, state_dir: state_dir)
      features = link&.features
      if features && !features.include?(Delivery::PARTICIPANT_ROLE_FEATURE)
        refusal = format(self::OLDER_WORKER_REFUSAL, id: id)
        return new(warning: refusal, refusal: refusal, code: self::OLDER_WORKER)
      end
      if link && !link.audiences.key?(Web::AudienceRef::BY_ROLE.fetch("participant"))
        refusal = format(self::AUDIENCE_NOT_SERVED_REFUSAL, id: id)
        return new(warning: refusal, refusal: refusal, code: self::AUDIENCE_NOT_SERVED)
      end

      count = session.tool_output_count
      outputs = "#{count} tool output#{"s" unless count == 1} so far"
      new(warning: format(self::WARNING, id: id, outputs: outputs))
    end

    # Whether sharing is on on this machine: the participants bundle is
    # installed and chi may use it (one manifest.json read, no worker;
    # InstalledBundles.standing, as chi web's panels read it). An invite
    # asks it (.of), and so do chi web's participant send and stop and
    # chi share ls's line; ls, cap and revoke never wait on it.
    def self.installed? = InstalledBundles.standing(self::BUNDLE)&.usable? == true
  end

  # The bundle that draws the participant audience.
  ShareTerms::BUNDLE = "participants"
  # The refusal's code (409 at chi web's Invite, SessionAccess::BadRequest's
  # code for chi share) and its words: no participants bundle here.
  ShareTerms::NOT_INSTALLED = "participants_not_installed"
  ShareTerms::NOT_INSTALLED_REFUSAL = "Sharing needs the participants bundle: chi bundle install participants"
  # The code of OLDER_WORKER_REFUSAL.
  ShareTerms::OLDER_WORKER = "worker_too_old"
  # The code of AUDIENCE_NOT_SERVED_REFUSAL.
  ShareTerms::AUDIENCE_NOT_SERVED = "audience_not_served"

  # The warning every invite shows: what a participant's turn does in the
  # session and how much its history holds.
  ShareTerms::WARNING = "%<id>s: a participant's turns act in this session with its tools (writes included; " \
                        "asks come to you) and read what its history holds (%<outputs>s)."
  # The refusal to invite anyone while the session's live worker predates
  # this chi's invites (Delivery::PARTICIPANT_ROLE_FEATURE): their link would
  # be dead on arrival.
  ShareTerms::OLDER_WORKER_REFUSAL = "%<id>s: #{Delivery::OLDER_THAN_PAIR}: restart the session first " \
                                     "(chi sessions restart %<id>s), then invite them"
  ShareTerms::AUDIENCE_NOT_SERVED_REFUSAL =
    "%<id>s: this session's worker doesn't serve participants (the participants bundle didn't load there, or it " \
    "started before you installed it): restart the session (chi sessions restart %<id>s), then invite them"
end
