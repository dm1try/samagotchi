# frozen_string_literal: true

require_relative "attach_link"
require_relative "../session"
require_relative "../bridge_client"
require_relative "../worker_link"
require_relative "../delivery"
require_relative "../session_inbox"
require_relative "../session_command_catalog"
require_relative "../degrade"
require_relative "../image_store"
require_relative "../session_metrics"
require_relative "../children_status"
require_relative "../session_manager"
require_relative "../installed_versions"
require_relative "../model_profile"
require_relative "../parent_report"
require_relative "../chi_invocation"
require_relative "../turn_flow"

module Samagotchi
  class TerminalUI
    # The AttachLink of a session on this machine: its worker's Bridge
    # (found through the sidecar in the session folder) and the session's
    # files under +state_dir+.
    class LocalLink
      include AttachLink

      # How long /exit --delete and /archive wait for the worker to let go
      # (AttachedLoop's defaults too).
      DELETE_WAIT = 10
      # /exit --delete on this machine (LocalLink's and AttachedLoop's
      # default): a user's delete, so a chain's newest link is undone and the
      # previous one comes back (SessionManager.delete_session's keywords),
      # and background tasks still running refuse it (RunningTasks REFUSE:
      # the line names chi sessions delete --stop-tasks).
      DELETE = lambda do |id|
        SessionManager.delete_session(id, stop: true, wait: DELETE_WAIT, revive_previous: true, refuse_continuing: true,
                                          running_tasks: SessionManager::RunningTasks::Policy::REFUSE)
      end
      # /archive on this machine (LocalLink's and AttachedLoop's default):
      # refused while background tasks it or a delegate started still run.
      ARCHIVE = lambda do |id|
        SessionManager.archive_session(id, wait: DELETE_WAIT, running_tasks: SessionManager::RunningTasks::Policy::REFUSE)
      end

      attr_reader :client

      # @param client [BridgeClient] the live worker's
      # @param state_dir [String] the state dir the worker was found in
      # @param delete_session [#call] session id -> deletes it
      # @param archive_session [#call] session id -> archives it
      #   (SessionManager::ArchiveResult)
      # @param installed_version [#call] -> the newest chi installed
      # @param children_counts [#call] session id -> ChildrenStatus::Counts
      def initialize(client:, state_dir: Session.default_state_dir,
                     delete_session: DELETE,
                     archive_session: ARCHIVE,
                     installed_version: -> { InstalledVersions.new.newest },
                     children_counts: ->(id) { ChildrenStatus.counts(id, state_dir: state_dir) })
        @client = client
        @session_id = client.session_id
        @host = BridgeClient::HOST
        @state_dir = state_dir
        @delete_session = delete_session
        @archive_session = archive_session
        @installed_version = installed_version
        @children_counts = children_counts
      end

      # The sidecar's worker, nil while none runs; gone once the session was
      # stopped (no worker is coming): its stop marker in +state_dir+.
      def live_worker
        id = @session_id
        return [:gone, "stopped"] if Session.stopped_marker?(id, state_dir: @state_dir)

        link = WorkerLink.resolve(session_dir, unlink: true)
        if link.is_a?(WorkerLink::Skew)
          @failure = link.message(id)
          return [:gone, "worker_newer"]
        end

        # Kept: the stream moves to this very client (EventStream), and
        # #switched takes it, port and secret, rather than reading again.
        @found = link.live? ? link.client(id, host: @host) : nil
        [@found, nil]
      end

      # A new worker's Bridge: the client #live_worker found for the stream
      # (the event names its port), with that worker's secret. An event that
      # names another worker is resolved again; a mismatched sidecar never
      # becomes a secretless client.
      def switched(event)
        port = AttachLink.event_port(event)
        found = @found
        candidate = if found&.port == port
                      found
                    else
                      link = WorkerLink.resolve(session_dir, unlink: true)
                      link.live? && link.port == port ? link.client(@session_id, host: @host) : nil
                    end
        @client = candidate if candidate
        candidate
      end

      # No sidecar to read: true, its Bridge answers (a P0-P2 worker refuses
      # a queue).
      def queues? = feature?(Delivery::QUEUE_FEATURE)

      # No sidecar to read: true, its Bridge answers (an older one's 404
      # not_found says so).
      def unqueues? = feature?(SessionInbox::UNQUEUE_FEATURE)

      # No sidecar to read: the line as it is.
      def line_for(line) = TurnFlow.line_for(line) { [*(TurnFlow::MORE_FEATURE if feature?(TurnFlow::MORE_FEATURE))] }

      # The worker's stats; a worker from before the stats route answers
      # only /state.
      def stats_metrics
        @client.get_json("stats")&.dig("metrics") || @client.get_json("state")&.dig("session_state_snapshot", "metrics")
      end

      # Stored in the session's images/ here (the worker's state dir).
      def ingest_images(paths)
        paths.map do |path|
          ref = ImageStore.ingest(session_dir, path: path)
          { file: ref[:file], name: ref[:name] }
        end
      end

      # SessionMetrics, in this machine's state dir: none for a prompt with
      # no turn id (an older session) or a session with no analytics.
      def saved_tool_records(turn_id)
        SessionMetrics.saved_tool_records(session_dir, turn_id)
      rescue SessionPaths::InvalidId
        []
      end

      def saved_turn_record(turn_id)
        SessionMetrics.saved_turn_record(session_dir, turn_id)
      rescue SessionPaths::InvalidId
        nil
      end

      def children_counts = @children_counts.call(@client.session_id)

      # The ones on disk but a session command's line, which runs as a
      # command (as chi web's show counts them: SessionShow#queued_prompts).
      def waiting_messages
        Degrade.call(:attached, "waiting_inputs_unreadable", fallback: 0) do
          SessionInbox.waiting_inputs(session_dir).count { |entry| !SessionCommandCatalog.builtin_registry.command?(entry[:prompt]) }
        end
      end

      def delete_session = @delete_session.call(@client.session_id)

      def archive_session = @archive_session.call(@client.session_id)

      def installed_version = @installed_version.call

      def default_model_name = ModelProfile.default_model_name

      def parent_strategy = ParentReport.strategy_for(@client.session_id, state_dir: @state_dir)

      def completions = Completions::ALL

      # chi share's on this machine: the grants store and the sidecar
      # under +state_dir+.
      def session_access
        require_relative "../session_access/local"
        @session_access ||= SessionAccess::Local.new(state_dir: @state_dir)
      end

      def reconnect_delays = BridgeClient::EventStream::REDISCOVER_DELAYS

      def via = ChiInvocation::HERE

      # The closing line says it all (unreachable, unknown_session); a worker
      # newer than this chi names itself.
      attr_reader :failure

      def close = nil

      private

      def session_dir = Session.session_dir(@session_id, state_dir: @state_dir)

      def feature?(name)
        link = WorkerLink.resolve(session_dir, unlink: false)
        !link.live? || link.features.include?(name)
      end
    end
  end
end
