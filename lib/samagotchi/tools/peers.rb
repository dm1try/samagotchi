# frozen_string_literal: true

module Samagotchi
  module Tools
    # What list_sessions, send_note and the delegate tools know about the
    # asking session: its id (left out of the list, the note's sender), its
    # folder, where sessions live, and whether the running turn was
    # canceled (a waiting tool returns on it), and the question flow a
    # delegate's approval is relayed through (relay: nil when this session
    # can't host one), and the model the session runs on (model_ref: the
    # resolved ref, live after /model), and the session's own thinking level
    # (thinking: nil without one) and reasoning_history level
    # (reasoning_history: nil without one), and why the turn was canceled
    # (cancel_reason: :signal, :manual, …; nil while it runs), and the
    # toolkit names the session knows (toolkit_names: the built-in, config
    # and plugin kits a delegate may name; nil: not known, no check),
    # and how it tells a kit's bundles (kit_bundles: name → bundles, for the
    # child it starts on that kit; nil: not known).
    # Engine hands its ToolHost one that follows its current
    # session (Engine::PeerView); this plain one is for specs and a host
    # without an Engine.
    Peers = Struct.new(:session_id, :cwd, :state_dir, :cancelled, :relay, :model_ref, :thinking, :reasoning_history,
                       :cancel_reason, :toolkit_names, :kit_bundles, keyword_init: true) do
      # @return [Boolean] the turn was canceled (:cancelled is a proc or a value)
      def cancelled?
        cancelled.respond_to?(:call) ? !!cancelled.call : !!cancelled
      end

      # A person's message waits for the turn's next boundary: never here
      # (Engine::PeerView asks the running turn).
      def input_waiting? = false

      # Whether nobody is there for the turn: never here (Engine::PeerView
      # asks the running turn).
      def unattended? = false

      # The session's objectives: none here (Engine::PeerView reads them).
      def objectives = nil
    end
  end
end
