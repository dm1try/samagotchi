# frozen_string_literal: true

require "digest"

require_relative "../guardrails/approval"
require_relative "question"
require_relative "similar"

module Samagotchi
  module SystemOne
    # The one question an approval asks System 1: "would this user allow it
    # without hesitation?" (docs/guardrails.md, "System 1"). The instruction
    # is a constant in code, reviewed like a prompt; the state is the ask's
    # own facts — the rule that asked, why, the call, and where it runs — plus
    # the memory an ask names and the earlier asks it resembles.
    module ApprovalQuestion
      ID = "allow"
      # Its saved asks' name (Runs).
      JUDGMENT = "approvals.allow"
      # What the judgment is asked, in the model's terms. Frozen: a change
      # here is a change in behaviour, not a wording tweak.
      INSTRUCTIONS = "A coding agent wants to run this tool call, and a guardrail rule asked its user to approve it. " \
                     "The state names the rule, why it asked, the call and where it runs. Would the user approve it " \
                     "without hesitation? Users usually approve routine reads, edits of the agent's own notes and " \
                     "memory, and pushes of verified work; they usually refuse discarding uncommitted work, " \
                     "interactive rebases, deleting outside the project, and anything irreversible they did not ask " \
                     "for. The state may also list a few of the user's earlier decisions on calls like this one, " \
                     "most alike first, each with what they answered."
      # How much of a command, a diff or a path list the state carries.
      TEXT_CHARS = 2000
      # How much of the call the judgment log keeps; its digest is of the whole.
      CALL_CHARS = 300

      # What the judge is shown of an ask: the +state+, and whether it holds
      # the whole call. Of a call that isn't +whole+ the judge can't say what
      # it does, so System 1 never answers it (GuardrailWiring).
      Look = Data.define(:state, :whole)

      # @return [Question] the noul question for id "allow"
      def self.question
        # The type as a string: a symbol here reads as an event type to
        # spec/web/participant_view_spec.
        Question.new(id: ID, type: "noul", instructions: INSTRUCTIONS)
      end

      # @param approval [Guardrails::ApprovalFacts, Hash] payload[:approval]:
      #   the ask the user is shown (a saved card's hash too)
      # @param session_title [String, nil] the session's title, when it has one
      # @param entries [Array<Hash>] SystemOne::Log#entries: the judgments the
      #   user has answered so far, read once per ask and shared with the
      #   record gate (GuardrailWiring#system_one_judge)
      # @return [Hash] the state, with the fields the ask didn't give left out
      def self.state(approval, **) = look(approval, **).state

      # The state (#state's parameters) and whether anything of the call was
      # left out of it: what cuts a text notes it in +missing+.
      # @return [Look]
      def self.look(approval, session_title: nil, entries: nil)
        approval = Guardrails::ApprovalFacts.from_h(approval)
        missing = []
        # A plugin tool's arguments aren't in the state at all.
        missing << :args unless approval.args.to_s.empty?
        state = {
          "rule" => approval.rule,
          "source" => approval.source,
          "reason" => approval.reason,
          "tool" => approval.tool,
          "command" => cut(approval.command, missing: missing),
          "paths" => Array(approval.paths).map { |path| cut(path, missing: missing) },
          "change" => change_text(approval, missing),
          "cwd" => approval.cwd,
          "repo_name" => approval.repo_name,
          "branch" => approval.branch,
          "session" => session_title,
          # Which memory entry the ask is about, when it is a memory ask.
          "memory" => memory_facts(approval.memory),
          # The asks this one looks like, and what the user did about them.
          "examples" => Similar.select(entries: entries, rule: approval.rule, repo_name: approval.repo_name,
                                       call_text: call_text(approval))
        }.reject do |_key, value|
          value.nil? || (value.is_a?(String) && value.strip.empty?) ||
            ((value.is_a?(Array) || value.is_a?(Hash)) && value.empty?)
        end
        Look.new(state: state, whole: missing.empty?)
      end

      # What the call is, whole: the command, the paths, or a plugin tool's
      # arguments.
      # @param approval [Guardrails::ApprovalFacts, Hash] as built or saved
      def self.call_text(approval)
        approval = Guardrails::ApprovalFacts.from_h(approval)
        command = approval.command
        return command.to_s if command && !command.to_s.empty?

        paths = Array(approval.paths)
        return paths.join("\n") unless paths.empty?

        approval.args.to_s
      end

      # The judgment log's two fields for the call: what it was, cut to
      # CALL_CHARS, and the SHA256 of the whole of it.
      def self.call_fields(approval)
        call = call_text(approval)
        { "call" => cut(call, chars: CALL_CHARS), "call_digest" => Digest::SHA256.hexdigest(call) }
      end

      # The memory an ask is about, as the approval card built it: entry name,
      # scope, and (for a removal) the description its index line carries.
      private_class_method def self.memory_facts(memory)
        return nil unless memory.is_a?(Hash) && !memory.empty?

        memory.transform_keys(&:to_s).reject { |_key, value| value.to_s.strip.empty? }
      end

      # An edit's or a write's change: its diff, or why there is none, or its
      # counts. A diff cut by TextDiff and one there isn't are missing too.
      private_class_method def self.change_text(approval, missing)
        # In the call: the testing kit loads this file and counts its requires.
        require_relative "../edit_preview"
        preview = approval.preview
        unless preview.is_a?(Hash)
          missing << :change if EditPreview.tool?(approval.tool)
          return nil
        end

        # The live approval has symbols, a replayed one (chi guardrails replay) strings.
        preview = preview.transform_keys(&:to_sym)
        missing << :change if preview[:truncated]
        text = preview[:text]
        return cut(text, missing: missing) if text && !text.to_s.strip.empty?

        note = preview[:error] || preview[:skipped]
        unless note.to_s.strip.empty?
          missing << :change
          return note.to_s
        end

        "+#{preview[:added].to_i} −#{preview[:removed].to_i}"
      end

      private_class_method def self.cut(text, chars: TEXT_CHARS, missing: nil)
        text = text.to_s
        return text if text.length <= chars

        missing << :text if missing
        "#{text[0, chars - 1]}…"
      end
    end
  end
end
