# frozen_string_literal: true

require_relative "../engine_peers"
require_relative "../log"
require_relative "../session"

module Samagotchi
  class Engine
    # The bound session and its prompt: #session= (its recap, metrics and
    # memories), its state dir, the relay's view, and the system prompt with
    # the memory names it holds. Writes @session, @session_state_dir,
    # @running_turn_messages, @memory_list_changes; reads @prompt_builder, @reprefill, @metrics,
    # @used_memories, @question_desk, @state_dir.
    module SessionPart
      # @return [Array<String>] deduped used memory names (thread-safe copy)
      def used_memory_names
        @used_memories.names
      end

      # @return [Array<String>] the memories the user muted in this session
      #   (normalized names), not those of the bundles that are out of it
      def muted_memory_names
        @muted_memory_names.dup
      end

      # @return [SessionBundles] which bundles are out of this session
      attr_reader :session_bundles

      # @return [Array<String>] sorted, deduped names the prompt carries or
      #   will carry on a fresh session
      def prompt_memory_names
        names = Array(@prompt_builder.prompt_memory_names) + Array(prompt_notes).map(&:name)
        names.map { |name| name.to_s.strip }.reject(&:empty?).uniq.sort
      end

      # @return [Array<Array(String, String, nil)>] prompt memory names and scopes
      def prompt_memories
        memories = Array(@prompt_builder.prompt_memories) + Array(prompt_notes).map { |note| [note.name, note.scope] }
        memories.map { |name, scope| [name.to_s.strip, scope] }.reject { |name, _| name.empty? }.uniq
                .sort_by { |name, scope| [name, scope.to_s] }
      end

      # @return [Array<String>] the names the session preloads (config baseline
      #   + --memory, minus mutes), known before the prompt is built, unlike
      #   #activated_memory_names
      def preloaded_memory_names
        @prompt_builder.preloaded_memory_names
      end

      # Where sessions live (a session's images/ are under it); a worker sets
      # its own.
      attr_writer :session_state_dir

      # The metrics load the session's saved records from its state dir, once.
      def bind_metrics(session)
        return unless session&.id

        @metrics.state_dir = session_state_dir
        @metrics.session_id = session.id
      end

      def session_state_dir = @session_state_dir || Session.default_state_dir

      # The running turn's metrics so far, saved as a turn a worker died in
      # would leave them (SessionMetrics#persist's running_turn): a worker's
      # turn checkpoint (TurnCheckpoint) calls it when it writes.
      # @return [Boolean] whether they were saved
      def checkpoint_metrics = @metrics.persist(state_dir: session_state_dir, running_turn: true)

      # What a Bridge adds to a plugin's ctx.messages while a turn runs (the
      # turn so far, as messages); nil without a Bridge (a one-shot).
      attr_writer :running_turn_messages

      # The system prompt for a target's loop (default: the effective model's):
      # the chat loop's leaves out the raw-prompt tool text, since its tools go
      # as schemas. Built once per loop (and again after a model switch) so the
      # prompt prefix, and the server's KV cache for it, stay stable.
      # @param model [EffectiveModel, nil]
      # @return [String]
      # The native prompt depends on the thinking level too (Gemma's token):
      # a level change builds it again. A build that
      # misses the cache names the model and the level through its own
      # lambdas (#model_identity, #turn_thinking), which resolve again.
      # +record+: false builds without recording (the turn-end warm-up's
      # prompt, which nothing sends as the session's: the session keeps the
      # parts, notes and memory index of the prompt its turn sent).
      def system_prompt(model = nil, record: true)
        model ||= effective_model
        chat = model.chat?
        level = chat ? nil : @model_settings.thinking_level(model)
        layers = model.llm_context_layers(@model_settings.llm_context_session_args)
        # The resets so far are this build's reasons (ReprefillMeter).
        @reprefill.take_words if record
        # One Built: a #reset! on another thread right after the build leaves it whole.
        build = -> { @prompt_builder.built_for(chat: chat, thinking: level, layers: layers, record: record) }
        return build.call.prompt unless record

        built = built_to_send(build)
        # What the turn's note says of the memory lists (#note_memory_lists): this build's.
        @memory_list_changes = built.index_changes

        @reprefill.head(parts: built.prompt_parts, layers: layers, thinking: level)
        # The memory indexes this prompt holds: /stats, the snapshot, analytics.json.
        @metrics.memory_index = built.memory_index
        # The model notes it carries: the session records them (/stats, /model, the web).
        record_prompt_notes(built.notes)
        # And the sizes of its parts (PromptPart), for the web's head view.
        record_prompt_parts(built.prompt_parts)
        built.prompt
      end

      # Drops the built system prompts, so the next turn builds them again,
      # and says why for the log (ReprefillMeter#changing: :model, :toolkit,
      # :plugin…). Any thread; both are nil while the Engine is built.
      def reset_prompt!(why)
        @reprefill&.changing(why)
        @prompt_builder&.reset!
      end
      private :reset_prompt!

      # The base prompt (specs, plugins' declarations).
      def assist_system_prompt(chat: false)
        @prompt_builder.base(chat: chat)
      end

      # The --memory names activated while building the prompt; the TerminalUI
      # mirrors them into its status line.
      def activated_memory_names
        @prompt_builder.activated_memory_names
      end

      # @return [Session] current session (Engine owns create/resume)
      attr_reader :session

      # This worker's relays of its delegates' approvals (memory only).
      # @return [RelayDesk]
      attr_reader :relay_desk

      # The relay's view of this Engine, or nil when it can't host a relay: a
      # worker's Engine only (its Bridge is what a child verifies against;
      # --non-interactive has no one to ask), never with a sync handler (no
      # wait loop, no watch).
      # @return [RelayPeer, nil]
      def relay_peer
        return nil unless interface == :worker && !@question_desk.sync_handler?

        RelayPeer.new(self)
      end

      # @return [String] the state dir holding this Engine's sessions
      def peer_state_dir = @state_dir

      # Set the current session outside a turn (the worker and the one-shot
      # do, before the first turn, so the messages API and recap see it)
      def session=(session)
        @session = session
        # Values for this run only were the last session's (#use_for_run).
        @model_settings.forget_run_values!
        # One session per worker or one-shot process: its records carry this sid.
        Log.session_id = session.id if session&.id
        # Its own recap values (chi --set recap.enabled=false) rebuild the job.
        rebuild_recap!
        # A woken worker's /stats and status line count the turns before it.
        bind_metrics(session)
        keep_sent_prompt(session) if session
        @used_memories.absorb(session)
        # Loaded on another model than its last turn ran on (a --resume
        # one-shot's --model, a worker woken after a /model with no turn since):
        # the saved ctx % was that model's window's. Drop it and count it as
        # /model does, on a configured window only: this runs before a
        # worker's Bridge serves, so no /props GET or model list here (a slow
        # or hung host would hold up the worker's start). No configured
        # window: no % (ctx ?) until the first generation reports one.
        return unless model_switched_since_last_turn?

        @metrics.forget_model_reports!
        announce_switched_context!(configured_only: true)
      end

      # What the session's last worker sent, for the first request of this
      # one to be compared with. Taken here: a /model or a served model's
      # first listing empties the session's parts before the first build.
      def keep_sent_prompt(session)
        written_by = session.written_by
        @reprefill.saved(parts: session.prompt_parts.to_a.dup, new_version: !written_by.nil? && written_by != VERSION,
                         cached: @metrics.snapshot.dig(:tokens, :cached_sum).to_i.positive?)
        keep_sent_prompt_text(session)
      end
      private :keep_sent_prompt
    end
  end
end
