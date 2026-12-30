# frozen_string_literal: true

require_relative "../client_id"
require_relative "../delivery"
require_relative "../session"
require_relative "../worker_link"
require_relative "../bridge/turn_accumulator"
require_relative "../bridge/turn_drawings"
require_relative "../degrade"
require_relative "../tools/delegate"
require_relative "../children_status"
require_relative "../context_move"
require_relative "../model_profile"
require_relative "../llm_context_side"

module Samagotchi
  # Loaded on first use: this autoload keeps SessionManager and its ~80
  # files unloaded until the delegate/session path needs them.
  autoload :SessionManager, File.expand_path("../session_manager", __dir__)

  module Plugin
    # ctx.sessions (docs/plugins.md, Sessions): other sessions, from a
    # plugin. A fork is an ordinary chi session in its own worker, shown in
    # every list as a child of this one (↳ parent).
    class Sessions
      # How long #stop waits for the child's worker to let go, as the web's
      # stop does.
      STOP_WAIT = 2

      # A fork, send, read or stop that couldn't be done; the message says why.
      class Error < StandardError; end

      # What starting a session can be refused by, answered as Error with
      # chi's own message: a model that is gone, a toolkit the config refuses,
      # a bad argument.
      REFUSED = [ModelProfile::MissingModel, Toolkit::Refused, ArgumentError].freeze

      # @param host [Host] session_id, cwd, model_name and state_dir
      # @param project [#call, nil] → ctx.project (Project), the project
      #   #list reads; nil: the host's folder's
      def initialize(host, project: nil)
        @host = host
        @project = project
      end

      # Start a child session from +messages+ (usually ctx.messages plus
      # more). With no prompt the child waits idle for the user; with one it
      # runs it as its first turn, and counts against session.max_children.
      # It keeps this session's own setup (SessionSetup: its llm_context values).
      # Each image a message names is copied into the child, or dropped with
      # a note in its message when its file is gone. This session's movable
      # attached context goes too (ContextMove), with a note naming it.
      # Side copies (LLMContextView.side: ctx.messages) go as the model read
      # them: a dropped step's are left out, the marks come off, and no
      # drawing of a turn that held one is carried (it would hold the
      # original), so the child never holds what you or a plugin hid.
      # @param messages [Array<Hash>] the child's conversation to start with
      # @param title [String, nil] what the lists show for it (the prompt, or
      #   the first user message, by default)
      # @param prompt [String, nil] the child's first turn
      # @return [String] the child's id
      # @raise [Error] no session yet, a scratch session (the child would
      #   outlive it), too many children running, or the model or toolkit the
      #   child starts on being refused (a config kit with an invalid groups:,
      #   a model that is gone)
      def fork(messages:, title: nil, prompt: nil)
        parent_id = @host.session_id.call or raise Error, "this session has no id yet"
        raise Error, "a scratch session starts no other sessions: they would outlive it" if @host.scratch&.call

        state_dir = self.state_dir
        prompt = prompt.to_s.strip.empty? ? nil : prompt.to_s
        check_children(parent_id, state_dir) if prompt
        messages, held = unmarked(messages)

        # The fork takes this session's movable attached context, its
        # subscriptions as its seed last had them, and the drawings of the
        # turns its seed keeps as they were (Bridge::TurnDrawings.carry).
        before_spawn = lambda do |forked|
          ContextMove.call(from: parent_id, to: forked.id, mode: :fork, seed: forked.messages, state_dir: state_dir)
          Degrade.call(:plugins, "fork_drawings_not_carried", fallback: 0) do
            Bridge::TurnDrawings.carry(from_dir: Session.session_dir(parent_id, state_dir: state_dir),
                                       to_dir: Session.session_dir(forked.id, state_dir: state_dir), messages: forked.messages,
                                       skip: held)
          end
        end
        child = SessionManager.spawn_session(
          prompt: prompt, working_directory: @host.cwd.call || Dir.pwd, model_name: (@host.fork_model || @host.model_name)&.call,
          parent_id: parent_id, messages: messages, preview: title,
          images_from: Session.session_dir(parent_id, state_dir: state_dir), state_dir: state_dir,
          setup: @host.setup&.call || SessionSetup.new, before_spawn: before_spawn,
          # The first prompt is the plugin's, as #send's is: no command of the
          # owner's (CommandIntake), a ! line refused.
          client_id: ClientId::PLUGIN
        )
        child.id
      rescue *REFUSED => e
        raise Error, e.message
      end

      # Send +text+ to session +id+ as a user message (it runs as a turn;
      # an idle session is woken, but one its owner stopped or archived is
      # not: refused). Waits up to 5 s for its worker, so call
      # it from an anytime command or your own thread, never a tool or hook
      # of a running turn. A running turn takes it at its next step; with
      # +delivery: :queue+ it runs as a turn of its own after that one
      # instead. A plugin never cuts the running turn's thinking.
      # @param delivery [Symbol, String, nil] nil or :next_step (default),
      #   :queue
      # @return [String] the id of the session it went to
      # @raise [Error] no such session, a one-shot owns it, it wasn't taken
      #   (a worker older than queueing refuses a queue; a stopped or
      #   archived session: session_stopped / session_archived; one being
      #   deleted: session_deleting; one a transition holds: link_continued,
      #   transition_busy), nobody confirmed it (it may have arrived: the
      #   message says so, and to check before sending again), or delivery
      #   is :cut or unknown
      def send(id, text, delivery: nil)
        raise Error, "nothing to send" if text.to_s.strip.empty?

        wire = plugin_delivery(delivery)
        state_dir = self.state_dir
        sid = resolve(id, state_dir)
        delivered = SessionManager.deliver_turn(sid, prompt: text.to_s, client_id: ClientId::PLUGIN, state_dir: state_dir,
                                                     delivery: wire)
        case delivered.status
        when :accepted then sid
        when :refused
          raise Error, "session #{sid[0, 8]} refused the message (#{delivered.error}#{": #{delivered.detail}" if delivered.detail})"
        when :timeout then raise Error, "session #{sid[0, 8]} #{delivered.refusal_text}"
        else raise Error, "the message to session #{sid[0, 8]} could not be written"
        end
      rescue SessionManager::ScratchSession => e
        raise Error, "session #{sid[0, 8]}: #{e.message}"
      rescue SessionManager::OwnedByTUI
        raise Error, "session #{sid[0, 8]} is #{OwnerLock::TUI_BUSY}, which takes no messages from others"
      end

      # The wire value for send's delivery: (nil for the default).
      def plugin_delivery(delivery)
        case delivery&.to_s
        when nil, "", Delivery::NEXT_STEP then nil
        when Delivery::QUEUE then Delivery::QUEUE
        when Delivery::CUT then raise Error, "plugins never cut: send it plain (the next step) or delivery: :queue"
        else raise Error, "delivery takes :next_step or :queue, not #{delivery.inspect}"
        end
      end
      private :plugin_delivery

      # Session +id+ now: from its worker when one runs (with a running turn
      # so far), else as saved.
      # @return [Hash] {id:, title:, status:, parent_id:, running:, messages:}
      #   (title: its own name, /title, else its first message's preview;
      #   messages without the system prompt, symbol keys)
      # @raise [Error] no such session
      def read(id)
        state_dir = self.state_dir
        sid = resolve(id, state_dir)
        session = Session.load(sid, state_dir: state_dir)
        messages = session.messages
        running = false
        if (live = live_snapshot(sid, state_dir))
          messages = Array(live["messages"]).map { |message| symbolize_message(message) }
          if (turn = live["current_turn"])
            running = true
            messages += Bridge::TurnAccumulator.messages_of(deep_symbolize(turn))
          end
        end
        sent = LLMContextView.side(messages)
        { id: sid, title: side_title(session, messages, sent), status: session.status.to_s, parent_id: session.parent_id,
          running: running, messages: without_system_head(sent) }
      end

      # This project's saved sessions (ctx.project's root and, for a marked
      # project, its memories key; a session in no project lists the sessions in none), newest updated first, archived
      # ones included, no test_run or scratch session (SessionStats.summaries:
      # the listing reflect's counts read too). Each file is parsed, so call
      # it from a background part; +changed_since+ (a Time) parses only the
      # files written after it.
      # @return [Array<Hash>] frozen {id:, title:, updated_at:, archived:}
      def list(changed_since: nil)
        require_relative "../session_stats"
        current = project
        project_id = current.kind == :marker ? current.key : nil
        SessionStats.summaries(project: current.root || :none, project_id: project_id,
                               changed_since: changed_since, state_dir: state_dir).map do |summary|
          { id: summary.id, title: summary.display_title, updated_at: summary.updated_at,
            archived: summary.archived ? true : false }.freeze
        end
      end

      # Every saved session's id (file names only, nothing parsed): what an
      # index of sessions keeps rows for; a deleted or pruned session's id
      # is gone from it.
      # @return [Array<String>]
      def present_ids
        require_relative "../session_stats"
        SessionStats.present_ids(state_dir: state_dir)
      end

      # This session's children, newest first (ChildrenStatus.of): delegates
      # and forks (delegate: false), archived ones only with +all+. It reads
      # every session's file, so call it on demand, not in a loop.
      # @return [Array<Hash>] frozen ChildrenStatus::Child fields (symbol
      #   keys); [] with no session yet
      def children(all: false)
        parent_id = @host.session_id.call or return []

        ChildrenStatus.of(parent_id, state_dir: state_dir, include_archived: all).map { |child| child.to_h.freeze }
      end

      # The enabled schedules whose target is +id+ (Schedules.waiting_on: the
      # same target predicate the tick uses, over one lenient read), for this
      # session's own children only (the same #child_of? check as #stop).
      # Never raises: an unreadable store, an unreadable chain walk or a
      # session file that cannot be read is no schedules — the caller names
      # a stop, not a schedule, and the Stop goes on.
      # @param id [String] the child's id or a unique prefix
      # @return [Array<Hash>] [{id:, title:}]
      def waiting_schedules(id)
        state_dir = self.state_dir
        sid = resolve(id, state_dir)
        parent_id = @host.session_id.call
        return [] unless parent_id && child_of?(sid, parent_id, state_dir)

        require_relative "../schedules"
        Schedules.waiting_on(sid, state_dir: state_dir)
      rescue StandardError
        []
      end

      # Stop one of this session's own children as `chi sessions stop` does
      # (by session id; no pid is read here), waiting up to STOP_WAIT s for
      # its worker to let go. Its transition lock is one try (this worker
      # holds its own owner.lock, so it never waits for one).
      # @return [String] the child's id
      # @raise [Error] not a child of this session, no such session, a
      #   one-shot owns it, or another change holds it (Busy's words)
      def stop(id)
        state_dir = self.state_dir
        sid = resolve(id, state_dir)
        parent_id = @host.session_id.call
        unless parent_id && child_of?(sid, parent_id, state_dir)
          raise Error, "session #{sid[0, 8]} is not a child of this session"
        end

        SessionManager.stop_session(sid, state_dir: state_dir, wait: STOP_WAIT, lock_wait: 0)
        sid
      rescue SessionManager::OwnedByTUI
        raise Error, "session #{sid[0, 8]} is #{OwnerLock::TUI_BUSY}; let it finish"
      rescue SessionTransition::Busy => e
        raise Error, e.message
      end

      private

      def state_dir = @host.state_dir&.call || Session.default_state_dir

      def project
        return @project.call if @project

        require_relative "project"
        Project.for(@host.cwd.call || Dir.pwd)
      end

      # A session file that won't load (corrupt) is an Error, not a crash
      # of the command that called stop.
      def child_of?(sid, parent_id, state_dir)
        Session.load(sid, state_dir: state_dir).parent_id == parent_id
      rescue ArgumentError => e
        raise Error, e.message
      end

      def resolve(id, state_dir)
        Session.resolve!(id.to_s.strip, state_dir: state_dir)
      rescue ArgumentError => e
        raise Error, e.message
      end

      def check_children(parent_id, state_dir)
        running = Tools::Delegate.running_children(parent_id, state_dir: state_dir)
        max = Tools::Delegate.max_children
        return if running.size < max

        raise Error, "#{running.size} child sessions of this session are running (the most is #{max}, " \
                     "#{Tools::Delegate::MAX_CHILDREN_KEY}): #{running.map(&:short_id).join(", ")}"
      end

      # The worker's turn snapshot (GET snapshot's "snapshot": messages,
      # current_turn), nil with no worker or no reply.
      def live_snapshot(sid, state_dir)
        live = WorkerLink.client(sid, session_dir: Session.session_dir(sid, state_dir: state_dir))&.get_json("snapshot")
        live.is_a?(Hash) && live["snapshot"].is_a?(Hash) ? live["snapshot"] : nil
      rescue StandardError
        nil
      end

      # Its /title, else its first preview as the model reads that prompt
      # (LLMContextView.side_field: a hidden or masked first prompt is not
      # handed out).
      def side_title(session, messages, sent)
        return session.display_title unless session.title.to_s.strip.empty?

        LLMContextView.side_field(messages, sent, session.first_preview.to_s, from: :first,
                                                                              form: ->(text) { Session.preview_of(text) })
      end

      def without_system_head(messages)
        first = messages.first
        system = first && first[:role].to_s == "system" && first[:kind].to_s.empty?
        system ? messages.drop(1) : messages
      end

      # +messages+ unfrozen, without side copies' marks (LLMContextView.side):
      # a dropped step's copies left out, a hidden copy kept as the model
      # read it. And the indexes (in the list returned) of the turns whose
      # drawing must not be carried: each hidden copy's, and the entry before
      # a left-out run (the same turn).
      # @return [Array(Array<Hash>, Array<Integer>)]
      def unmarked(messages)
        held = []
        kept = Array(messages).each_with_object([]) do |message, list|
          if message.is_a?(Hash) && LLMContextView.left_out?(message)
            held << (list.size - 1) unless list.empty?
            next
          end
          held << list.size if LLMContextView.hidden?(message)
          list << unfrozen(message.is_a?(Hash) ? message.except(LLMContextView::HIDDEN, LLMContextView::LEFT_OUT) : message)
        end
        [kept, held.uniq]
      end

      # A message a plugin got frozen (ctx.messages), as a session holds it.
      def unfrozen(message)
        message.to_h { |key, value| [key.to_sym, value.frozen? && value.is_a?(String) ? value.dup : value] }
      end

      # Symbol keys, as Session.load gives them (its image refs too).
      def symbolize_message(message)
        message = message.transform_keys(&:to_sym)
        message[:images] = message[:images].map { |ref| ref.transform_keys(&:to_sym) } if message[:images].is_a?(Array)
        message
      end

      def deep_symbolize(value)
        case value
        when Hash then value.to_h { |k, v| [k.to_sym, deep_symbolize(v)] }
        when Array then value.map { |v| deep_symbolize(v) }
        else value
        end
      end
    end
  end
end
