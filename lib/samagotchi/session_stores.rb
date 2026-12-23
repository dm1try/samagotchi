# frozen_string_literal: true

module Samagotchi
  # The files that hold state for a session, including stores outside its
  # sidecar directory. `corpus_dir` is relative to the compatibility corpus;
  # STATE is its root, the state dir beside `sessions/`, where the stores
  # that keep every session's lines sit (SystemOne::RunsStore's
  # system_one/runs/, ContextCandidatesLog's file).
  # A `file` ending in "/" is a folder of files (PeerMailbox's in/, the runs).
  # A Symbol in `continue` names the carry step; a String explains why it stays.
  module SessionStores
    Store = Data.define(:file, :owner, :removal, :cross_version, :continue, :corpus_dir, :corpus_exception) do
      def initialize(file:, owner:, removal:, cross_version:, continue:, corpus_dir:, corpus_exception: nil)
        super
      end

      def carried? = continue.is_a?(Symbol)

      def corpus_exception? = !corpus_exception.nil?
    end

    SIDE_CAR = "sessions/compat-session"
    CONTEXT = "context/sessions/compat-session"
    MAILBOX = "mailbox/compat-session/claude"
    STATE = "."
    # A continue leaves the messages with the previous link: its :peers
    # step only reads them, for the one note. The pairing (link.json) is
    # carried: copied to the new link, so a say follows the chain.
    MAILBOX_STAYS = "the messages stay with the previous link (its unread ones reach the next one as one note, " \
                    "SessionContinue :peers); a say there goes to the chain's live link"

    STORES = [
      # The conversation of a split session (session.split_messages): <id>.json names its generation.
      Store.new(file: "messages-<gen>.jsonl", owner: "SessionMessages", removal: :session_files, cross_version: true,
                continue: "the conversation stays with the previous link; the new link saves its own", corpus_dir: nil,
                corpus_exception: "a generation-named file: ReleaseTools records the compat-split session, " \
                                  "readers_spec loads it"),
      Store.new(file: "archived", owner: "ArchiveStore", removal: :session_files, cross_version: true,
                continue: "the archived link remains its own session", corpus_dir: SIDE_CAR),
      Store.new(file: "state.json", owner: "PluginSessionState", removal: :plugin_session_state, cross_version: false,
                continue: "bundle state stays with the archived link", corpus_dir: nil),
      Store.new(file: "left.json", owner: "ContextSources", removal: :context_sources, cross_version: true,
                continue: :context, corpus_dir: CONTEXT),
      Store.new(file: "participants.json", owner: "Participants", removal: :participants, cross_version: true,
                continue: "a continue ends the previous link's participants", corpus_dir: SIDE_CAR),
      Store.new(file: "participant_images.json", owner: "ParticipantUploads", removal: :session_files, cross_version: true,
                continue: "a continue ends the previous link's participants", corpus_dir: SIDE_CAR),
      Store.new(file: "participant_prompts.json", owner: "ParticipantPrompts", removal: :session_files, cross_version: true,
                continue: "a continue ends the previous link's participants", corpus_dir: SIDE_CAR),
      # Each audience viewer's view of the session (one folder per audience
      # and viewer: a participant's is participant-<grant id>), the worker's
      # write; chi web shows it when no worker serves them.
      Store.new(file: "view/<audience>-<viewer>/", owner: "AudienceViewStore", removal: :session_files,
                cross_version: false, continue: "a continue ends the previous link's participants", corpus_dir: nil,
                corpus_exception: "participants keep no compatibility (epic r6)"),
      Store.new(file: "runs/", owner: "SystemOne::RunsStore", removal: :system_one_runs, cross_version: true,
                continue: "saved judgments belong to the previous link", corpus_dir: "system_one"),
      Store.new(file: "context_candidates.jsonl", owner: "ContextCandidatesLog", removal: :context_candidates_log,
                cross_version: true, continue: "candidate records belong to the previous link", corpus_dir: STATE),
      Store.new(file: "bridge.json", owner: "WorkerSidecar", removal: :session_files, cross_version: true,
                continue: "the bridge endpoint belongs to the old worker", corpus_dir: SIDE_CAR),
      Store.new(file: "cards.json", owner: "Bridge::CardStore", removal: :session_files, cross_version: true,
                continue: "cards describe turns in the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "create_notice_result.json", owner: "Web::AskCreate", removal: :session_files, cross_version: false,
                continue: "create-scoped retry metadata is not carried into a continue", corpus_dir: SIDE_CAR),
      # The bundles' own chips (ctx.chips): read by chi web with no worker running.
      Store.new(file: "chips.json", owner: "SessionChips", removal: :session_files, cross_version: true,
                continue: "a continue copies nothing; the bundle sets its chips again", corpus_dir: SIDE_CAR),
      # The words of the bundles' view: panels (ctx.panels): a worker's own,
      # removed as the next one starts; chi web shows them only while it is live.
      Store.new(file: "panels.json", owner: "Plugin::PanelWords", removal: :session_files, cross_version: false,
                continue: "a worker removes it as it starts; the bundle says its words again", corpus_dir: SIDE_CAR),
      # A bundle that runs a version a new worker would not load (hot reload B): the next worker's
      # start line. Copied at a continue, so the new link says it too.
      Store.new(file: "plugin_trials.json", owner: "Plugin::StartLines", removal: :session_files, cross_version: false,
                continue: :plugin_trials, corpus_dir: nil),
      Store.new(file: "pending_card.json", owner: "Bridge::PendingCard", removal: :session_files, cross_version: true,
                continue: "an open card belongs to its running turn", corpus_dir: SIDE_CAR),
      # Where the session stands, one line (the cards' line 2): the worker's, read by chi web with no worker too.
      Store.new(file: "now.json", owner: "Bridge::NowLine", removal: :session_files, cross_version: true,
                continue: "the line says where the previous link stood", corpus_dir: SIDE_CAR),
      # Which background tasks go on: the worker's, read by the session lists.
      Store.new(file: "work.json", owner: "WorkMark", removal: :session_files, cross_version: true,
                continue: "the tasks belong to the previous link", corpus_dir: nil,
                corpus_exception: "the corpus worker's pid is always dead, so a reader always answers nil"),
      Store.new(file: "turn_drawings.jsonl", owner: "Bridge::TurnDrawings", removal: :session_files, cross_version: true,
                continue: "drawings describe turns in the previous link", corpus_dir: "sessions/compat-drawn"),
      Store.new(file: "move.json", owner: "ChildMove", removal: :session_files, cross_version: true,
                continue: "an interrupted move belongs to the previous continue", corpus_dir: SIDE_CAR),
      Store.new(file: "continued_from.json", owner: "ContinuedFrom", removal: :session_files, cross_version: true,
                continue: "the record names the continue that made this link", corpus_dir: SIDE_CAR),
      Store.new(file: "continue.json", owner: "ContinueIntent", removal: :session_files, cross_version: true,
                continue: "the intent records the previous link's continue", corpus_dir: SIDE_CAR),
      Store.new(file: "objectives.lock", owner: "Objectives", removal: :session_files, cross_version: false,
                continue: "a lock is not session data", corpus_dir: SIDE_CAR),
      Store.new(file: "objectives_cards.json", owner: "Objectives", removal: :session_files, cross_version: true,
                continue: "proposal answers belong to the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "objective_checks.jsonl", owner: "ObjectivesCheck", removal: :session_files, cross_version: true,
                continue: "checks belong to the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "objective_tracks.jsonl", owner: "ObjectivesTrack", removal: :session_files, cross_version: true,
                continue: "tracks belong to the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "peer_exchanges.jsonl", owner: "PeerExchanges", removal: :session_files, cross_version: true,
                continue: "exchanges stay with the previous link; the new pairing starts empty", corpus_dir: nil,
                corpus_exception: "older readers do not read peer exchange metadata"),
      # A peer's side of the session (PeerMailbox): <state>/mailbox/<id>/<peer>/.
      # The pairing is copied to the new link (SessionContinue :peers).
      Store.new(file: "link.json", owner: "PeerMailbox", removal: :peer_mailbox, cross_version: true,
                continue: :peers, corpus_dir: MAILBOX),
      Store.new(file: "in/", owner: "PeerMailbox", removal: :peer_mailbox, cross_version: true,
                continue: MAILBOX_STAYS, corpus_dir: MAILBOX),
      Store.new(file: "lock", owner: "PeerMailbox", removal: :peer_mailbox, cross_version: false,
                continue: "a lock is not session data", corpus_dir: nil),
      # Who is here and who waits (PeerPresence): <state>/mailbox/.here/<peer>/.
      # A wait follows a continue (SessionContinue :peers); a pairing's file
      # names the link that paired.
      Store.new(file: "waiting/<id>.json", owner: "PeerPresence", removal: :peer_presence, cross_version: false,
                continue: :peers, corpus_dir: nil,
                corpus_exception: "a 10-minute mark, outside the session's folder: no older reader"),
      Store.new(file: "paired/<peer session>/<id>", owner: "PeerPresence", removal: :peer_presence, cross_version: false,
                continue: "a pairing's file names the link that paired; a resume pairs through the chain's live link",
                corpus_dir: nil, corpus_exception: "an empty file outside the session's folder: no older reader"),
      # What the worker did with each peer message (PeerReceipts).
      Store.new(file: "peer_receipts.json", owner: "PeerReceipts", removal: :session_files, cross_version: true,
                continue: MAILBOX_STAYS, corpus_dir: SIDE_CAR),
      Store.new(file: "peer_outbox/<peer>/", owner: "PeerOutbox", removal: :session_files, cross_version: false,
                continue: :peers, corpus_dir: nil),
      Store.new(file: "<peer>/{waiting,offered,ended}/<peer session>/<id>", owner: "PeerOutbox", removal: :peer_outbox,
                cross_version: false, continue: :peers, corpus_dir: nil),
      Store.new(file: "owner.lock", owner: "OwnerLock", removal: :session_files, cross_version: false,
                continue: "the owner lock is not session data", corpus_dir: SIDE_CAR),
      Store.new(file: "reminders.json", owner: "ReminderCarry", removal: :session_files, cross_version: true,
                continue: "a restart hand-off is not a continue carry", corpus_dir: SIDE_CAR),
      Store.new(file: "recap.json", owner: "RecapStore", removal: :session_files, cross_version: true,
                continue: "the recap remains with the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "stopped", owner: "Session", removal: :session_files, cross_version: true,
                continue: "the stop marker belongs to the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "parent.json", owner: "Session", removal: :session_files, cross_version: true,
                continue: :children, corpus_dir: SIDE_CAR),
      Store.new(file: "starting", owner: "StartingMarker", removal: :session_files, cross_version: true,
                continue: "a start marker belongs to its spawn", corpus_dir: nil,
                corpus_exception: "the corpus marker would always be stale, so it cannot pin the live-start handshake"),
      Store.new(file: "thinking_tails.jsonl", owner: "ThinkingTails", removal: :session_files, cross_version: true,
                continue: "generation tails remain with the previous link", corpus_dir: SIDE_CAR),
      Store.new(file: "delegates.json", owner: "Tools::DelegateCursors", removal: :session_files, cross_version: true,
                continue: :children, corpus_dir: SIDE_CAR),
      Store.new(file: "delegates.lock", owner: "Tools::DelegateCursors", removal: :session_files, cross_version: false,
                continue: "a lock is not session data", corpus_dir: SIDE_CAR)
    ].freeze

    def self.removal_stores = STORES.map(&:removal).uniq.freeze

    def self.corpus_stores = STORES.select(&:cross_version).freeze
  end
end
