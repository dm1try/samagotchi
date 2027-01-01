# frozen_string_literal: true

require_relative "objectives"
require_relative "tools/forward"
require_relative "unanswered_limit"

module Samagotchi
  # The views of an Engine its peers get: the tool host's tools
  # (ToolHost::Services#peers, Engine#wire_kernel) and a delegate's approval relay
  # (Engine#relay_peer).
  class Engine
    # The running turn's id as other threads see it (TurnState), nil
    # between turns: what PeerView#turn_id reads.
    def running_turn_id = @turn_state.context&.id

    # Whether nobody is there for the running turn (TurnContext#unattended):
    # what PeerView#unattended? reads.
    def running_turn_unattended? = !!@turn_state.context&.unattended

    # The minutes a question of the running turn waits (RelayPeer), nil: for good.
    def running_turn_unanswered_minutes = UnansweredLimit.minutes(@turn_state.context)

    # How many messages the running turn forwarded (the forward tool's limit).
    # @return [Tools::Forward::Count]
    def forward_count = @forward_count ||= Tools::Forward::Count.new

    # The tool host's Tools::Peers, following the current session. cancelled?
    # is the running turn's cancel, for a tool that waits (delegate_result):
    # the controller is set from another thread and a tool gets no other
    # way to see it. input_waiting? is whether a person's message waits for
    # the running turn's next boundary (task_wait and the delegate tools' waits
    # return on it, execute hands its command over early).
    PeerView = Struct.new(:engine) do
      def session_id = engine.session&.id
      # The running turn's id (ask_session's request_id), nil between turns.
      def turn_id = engine.running_turn_id
      # The forward tool's count of its turn's messages.
      def forward_count = engine.forward_count
      def cwd = engine.session&.working_directory
      def project_root = engine.session&.project_root
      def project_id = engine.session&.project_id
      def state_dir = engine.peer_state_dir
      def cancelled? = !!engine.active_cancel_controller&.cancelled?
      def cancel_reason = engine.active_cancel_controller&.reason
      def input_waiting? = engine.input_waiting?
      # Whether nobody is there for the running turn: its delegates are told so.
      def unattended? = engine.running_turn_unattended?
      def relay = engine.relay_peer
      def model_ref = engine.effective_model_ref
      def thinking = engine.thinking_override
      def reasoning_history = engine.reasoning_history_override
      # The kits a delegate may start its child on (Engine#toolkit_kits).
      def toolkit_names = engine.toolkit_kits.keys
      # name → the bundles a kit comes from (Engine#kit_bundles), so its child has them.
      def kit_bundles = engine.method(:kit_bundles)

      # The session's objectives now (the objectives tool), nil outside one.
      def objectives
        session = engine.session
        session && Objectives.current(session.id, session.messages, state_dir: engine.peer_state_dir)
      end

      # A proposed change: its card shows at the turn's end (Engine#propose_objective).
      def propose_objective(proposal) = engine.propose_objective(proposal)
    end

    # What the approval relay needs from the parent's Engine (Peers#relay):
    # its own question flow, which every UI attached to it answers.
    RelayPeer = Struct.new(:engine) do
      # A card with the child's limit only, in a turn with none (a person's):
      # its end doesn't keep the turn's later cards from being shown.
      def open_question(fields, watch: nil) = engine.open_question(fields, watch: watch, counts: !unanswered_minutes.nil?)
      def unanswered_minutes = engine.running_turn_unanswered_minutes
      def interface = engine.interface
      def relay_desk = engine.relay_desk
    end
  end
end
