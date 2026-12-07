# frozen_string_literal: true

require "samagotchi/bridge"
require "samagotchi/session"
require "samagotchi/session_observer"
require "samagotchi/participant_audience"
require "samagotchi/participant_turns"
require "samagotchi/audience_view_store"
require "samagotchi/testing/waiting"

# A participant's view on disk as their worker writes it at an attach: the
# participant audience's own instance (Bridge::Audience, its backfill
# through ParticipantTurns, the gate, ParticipantFold, then its persist to
# AudienceViewStore) over the session's saved messages, registered as
# Worker#audiences registers it. For the specs that read a participant's
# show with no worker running: that show is their view on disk, never the
# session file (docs/internals/participants.md, The main page's show).
module ParticipantViewBackfill
  extend Samagotchi::Testing::Waiting

  # An active-grants watch of one grant (ParticipantsWatch's #active).
  Watch = Struct.new(:grant_id) do
    def active = [{ id: grant_id }]
  end

  module_function

  # Writes +grant_id+'s view of +session+ (its messages as they are now)
  # and waits for it on disk.
  # @param secrets [Array<String>] the owner's literals the gate redacts
  # @return [Samagotchi::AudienceViewStore::View]
  def write(session, grant_id, state_dir:, secrets: [])
    session_dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
    FileUtils.rm_rf(Samagotchi::AudienceViewStore.dir(session_dir, "participant", grant_id))
    messages = session.messages.map { |message| message.transform_keys(&:to_sym) }
    registration = Samagotchi::ParticipantAudience.registration(
      watch: Watch.new(grant_id), cwd: session.working_directory, secrets: -> { secrets }, session_dir: -> { session_dir },
      first_turn_id: -> { session.parent_id.to_s.empty? ? nil : Samagotchi::ParticipantTurns.first_turn_id(messages) }
    )
    audience = Samagotchi::Bridge::Audience.new(registration: registration, viewer: grant_id, event_log: Samagotchi::SessionObserver.new,
                                                messages: -> { messages }, stopped: -> { false }, poll_interval: 0.02,
                                                on_detach: ->(*) {})
    audience.start
    view = nil
    wait_for("#{grant_id}'s view on disk") { view = Samagotchi::AudienceViewStore.read(session_dir, "participant", grant_id) }
    view
  ensure
    audience&.detach
  end
end
