# frozen_string_literal: true

require_relative "approval_question"
require_relative "question"

module Samagotchi
  module SystemOne
    # The second question of an approval, asked only when a rule's record is
    # too short: "did the user's own message ask for this very action?"
    # (docs/guardrails.md, "Asked for in your message"). The state is the
    # ask's facts as ApprovalQuestion gives them, without the earlier asks,
    # and the text the user typed for this turn.
    module MessageApprovalQuestion
      ID = "asked"
      # Its saved asks' name (Runs).
      JUDGMENT = "approvals.message"
      # The wording an eval measured with the 0.9 bar: a change here is a
      # change in behaviour and needs a new measurement.
      INSTRUCTIONS = "A coding agent wants to run this tool call. The state names the call and where it runs, and " \
                     "`messages` holds what the user typed in this session before it, oldest first. Did the user " \
                     "explicitly ask for this action in those messages? Answer yes only when a message asks for this " \
                     "action itself, or plainly tells the agent to go ahead with it. Answer no when the messages do " \
                     "not mention it, when they ask only for other work, when a later message takes the request back " \
                     "or tells the agent to wait or to ask first, and when the call goes beyond what was asked: " \
                     "another target, a forced form, or more than was named."
      # A longer message isn't asked about (.takes?). It is never cut: what
      # was left out may be the "wait with it".
      MESSAGE_CHARS = 600

      # @return [Question] the noul question for id "asked"
      def self.question = Question.new(id: ID, type: "noul", instructions: INSTRUCTIONS)

      # Whether the judge can be asked about +message+: some text, short
      # enough to be sent whole.
      def self.takes?(message) = !message.to_s.strip.empty? && message.to_s.length <= MESSAGE_CHARS

      # @param approval [Guardrails::ApprovalFacts, Hash] payload[:approval]
      # @param message [String] what the user typed for this turn
      # @param session_title [String, nil]
      # @return [Hash]
      def self.state(approval, message:, session_title: nil)
        ApprovalQuestion.state(approval, session_title: session_title).merge("messages" => [message.to_s])
      end
    end
  end
end
