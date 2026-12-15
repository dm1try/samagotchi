# frozen_string_literal: true

require_relative "../llm_context_view"
require_relative "../revise_drop"
require_relative "../turn_stages/verify_anchors"

module Samagotchi
  class Engine
    # Verify and Revise anchors (TurnStages::VerifyAnchors): #begin_turn
    # checks a Verify turn's claim, #end_turn's event step stamps the opening
    # and records the verdict; a Revise turn that revised drops the old
    # answer from what the model is sent (ReviseDrop). Reads @verify_anchors.
    module VerifyPart
      private

      # The anchors' stage (TurnStages::VerifyAnchors).
      attr_reader :verify_anchors

      def build_verify_anchors = TurnStages::VerifyAnchors.new

      # #end_turn's stamp on the opening (+kept+, the messages the turn
      # keeps; TurnStages::VerifyAnchors#stamp_opening) and, when it names
      # a turn this one revised, the old answer's drop (ReviseDrop: its ✂
      # row on the turn's stream). A turn that stopped at its step limit
      # (+exhausted+, ended as "completed") keeps its stamp but drops
      # nothing: it has no finished new answer. Returns the stamped
      # ReviseAnchor, or nil.
      def stamp_turn_opening(kept, turn, outcome, exhausted: false)
        revises = @verify_anchors.stamp_opening(kept, turn, outcome)
        if revises && !exhausted
          settings = turn.context.settings
          ReviseDrop.call(kept, turn_id: turn.id, revises: revises,
                                strategy: settings&.llm_context&.strategy || LLMContextView::NONE,
                                emit: ->(event) { emit_event(turn.on_event, turn.tag(event)) },
                                price: settings&.price, model: turn.context.model_name)
        end
        revises
      end
    end
  end
end
