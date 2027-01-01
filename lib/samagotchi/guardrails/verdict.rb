# frozen_string_literal: true

module Samagotchi
  module Guardrails
    # The gate's verdict for one tool call. Voters (hooks now, rules later)
    # call #deny! or #ask!; the strictest vote wins (deny > ask > allow) and
    # a vote never relaxes it, so a deny is sticky. Of two equal votes the
    # first one stays, except that a protected rule's ask (PROTECTED_RULES)
    # takes over an unprotected ask: its rule id is what a parent's answer
    # and a stored approval are checked against, and the offered scopes
    # narrow to both asks' common ones. A second rule's ask takes rule grants
    # out (#second_rule_asks!): the one id it keeps can't answer for both.
    class Verdict
      STRICTNESS = { allow: 0, ask: 1, deny: 2 }.freeze
      # Rules that ask about chi's own config and hooks: the core
      # ProtectedPaths asks and the guardrails bundle's shell rule; and a
      # command source for attached context (it runs later, ungated); chi
      # broadcast, which is the user's; the bundle's asks before a memory
      # that reaches the system prompt, or a model overlay, is written (a
      # parent model would be writing a model's prompt); and the bundle's
      # asks before answering chi's questions around chi answer (a parent
      # allowing one would answer a grandchild's question as the user); and
      # a shell command that names a bundle's secrets (ProtectedPaths); and
      # a schedule's condition set from the shell (chi-schedule-if: a shell
      # command chi's tick runs later, ungated); and the agent's own ask to
      # load plugin code into its session (plugin-switch, Plugin::AgentSwitch:
      # the code runs inside chi, outside every tool approval); and a
      # plugin's edits that stop sending more than half of the conversation
      # in one turn (llm-context-wipe, LLMContextBatch::Guard) or change a
      # message that is not the model's (llm-context-edit); and a write or
      # edit in a git hooks folder (git-hooks-path-write), as
      # shell-touches-chi asks for from the shell.
      # A parent agent may never allow them (ParentApprovals.protected?,
      # ParentPolicy's user_only); System 1 may, only if the user lists the
      # rule by name in guardrails.system_one.rules, and never for the
      # chi-answer/chi-broadcast/chi-send-edits/chi-schedule-if/plugin-switch/llm-context-* ones (SystemOne::SelfProtect::NEVER_AUTO).
      PROTECTED_RULES = %w[chi-config chi-home chi-shim chi-hooks shell-touches-chi chi-context-cmd chi-broadcast prompt-memory-write
                           chi-send-edits model-overlay-write chi-answer-piped chi-answer-http chi-command-http bundle-secrets-shell
                           chi-schedule-if plugin-switch llm-context-wipe llm-context-edit
                           git-hooks-path-write].freeze
      SCOPES = %w[once session repo rule].freeze
      # Who answered an ask when it was a parent agent, not the user.
      PARENT_AGENT = "parent agent"
      # How a deny's text opens, before "(who decided): why". Saved in the
      # session with the result, where GuardBlocks finds it.
      DENIED = "denied by guardrail"
      # What parts a deny's reason from its advice to the model.
      NOT_ASKED = "The user was not asked."
      DO_NOT_RETRY = "Do not retry it or reach the same result another way; ask the user how to proceed."
      # The advice where nobody can answer: in a --non-interactive run, and
      # after an approval nobody answered (Approval.settle).
      GO_ON = "Go on with the work that does not need it. End your reply with what was not done and what you need from the user."
      NOBODY_TO_ASK = "Do not retry it or reach the same result another way. #{GO_ON}".freeze

      attr_reader :decision, :reason, :rule, :source, :scopes, :decided_by
      # The call to dispatch; a hook may have replaced the original one.
      attr_accessor :call
      # The Context and the final call's Targets (set by the Gate).
      attr_accessor :context, :targets
      # The scope the user allowed an ask for ("once", "session", …).
      attr_accessor :scope
      # System 1's judgment that decided an ask, when it did: {id:, p:}, and
      # {via: "message", asked_p:} when the user's own message asked for the call.
      attr_accessor :judgment

      # An ask no stored approval answers (Gate#settle_ask): the one a
      # participant's pair turn gets before a write outside the project
      # (PairBoundary), which the owner decides each time.
      attr_writer :fresh_ask

      def fresh_ask? = @fresh_ask == true

      # Whether a second distinct rule asks about this call (#second_rule_asks!).
      def second_rule_ask? = @second_rule_ask == true

      def initialize(call:)
        @call = call
        @decision = :allow
        @reason = nil
        @rule = nil
        @source = nil
        @scopes = SCOPES
        @decided_by = nil
        @legacy = false
        @note = nil
        @note_first = false
        @voter = nil
        @advice = nil
        @ask_rules = []
      end

      # Every rule id that asked about this call, in the order they voted
      # (Rules#check), including one whose vote did not take over. The ask
      # names a single rule (#rule); the rest are #other_ask_rules.
      attr_reader :ask_rules

      # A rule that asks, recorded whatever became of its vote.
      def note_ask_rule(rule)
        id = rule.to_s
        @ask_rules << id unless id.empty? || @ask_rules.include?(id)
        self
      end

      # The rules that asked besides the one the ask names: nil when only one
      # rule asked, so a judgment line carries nothing extra.
      def other_ask_rules
        others = @ask_rules - [rule.to_s]
        others.empty? ? nil : others
      end

      # @param rule [String, nil] the rule id, when a rule decided
      # @param source [String, nil] where the rule came from ("config", "bundle x")
      # @param advice [String, nil] what the model should do instead, in
      #   place of the fixed "Do not retry it…" tail (a hook that rejects a
      #   call so the model retries it corrected)
      def deny!(reason, rule: nil, source: nil, decided_by: "hook", advice: nil)
        @advice = advice.to_s.strip.empty? ? nil : advice.to_s.strip if vote(:deny, reason, rule: rule, source: source, decided_by: decided_by)
        self
      end

      # @param scopes [Array<String>, nil] which approval scopes the user may
      #   pick (default all of SCOPES)
      def ask!(reason, scopes: nil, rule: nil, source: nil, decided_by: "hook")
        earlier = ask? ? @scopes : nil
        return self unless vote(:ask, reason, rule: rule, source: source, decided_by: decided_by)

        picked = Array(scopes).map(&:to_s) & SCOPES
        picked = SCOPES if picked.empty?
        picked &= earlier if earlier
        @scopes = picked.empty? ? %w[once] : picked
        self
      end

      # A second distinct rule asks about this call (Rules#check). The ask
      # names one rule, and a rule grant or System 1's record is about that
      # rule alone, so neither answers for the other's: no rule-scope entry
      # matches it (Approvals.find_in), System 1 doesn't auto-allow it, and it
      # offers what both rules allow, minus the rule. An exact-call entry
      # (session, repo) still answers: it is keyed on the whole command.
      # @param scopes [Array<String>, nil] the second rule's scopes (default all)
      def second_rule_asks!(scopes = nil)
        @second_rule_ask = true
        allowed = Array(scopes).map(&:to_s) & SCOPES
        allowed = SCOPES if allowed.empty?
        left = (@scopes & allowed) - %w[rule]
        @scopes = left.empty? ? %w[once] : left
        self
      end

      def self.protected_rule?(rule) = PROTECTED_RULES.include?(rule.to_s)

      # A before_tool_call hook set the old event[:blocked] flag. Its model
      # text stays "blocked by guardrail: <reason>".
      def legacy_deny!(reason)
        @legacy = true if vote(:deny, reason, decided_by: "hook")
        self
      end

      # Back to allow (guardrails disabled: a hook's ask doesn't count).
      def drop_ask!
        return self unless ask?

        @decision = :allow
        @reason = @rule = @source = @decided_by = @voter = @advice = nil
        @scopes = SCOPES
        self
      end

      # The user (or the lack of one) settled an ask.
      # @param note [String, nil] for a deny, what the model is told about
      #   the user ("The user declined.", "No one to approve it.")
      # @param advice [String, nil] for a deny, in place of "Do not retry it…"
      # @param note_first [Boolean] the deny is about the answer (or that there
      #   was none), not the rule: its text opens with +note+
      def settle!(decision, decided_by: "user", note: nil, advice: nil, note_first: ["user", PARENT_AGENT].include?(decided_by))
        @decision = decision
        @decided_by = decided_by
        @note = note
        @note_first = note_first
        @advice = advice if advice
        self
      end

      def allow? = @decision == :allow
      def ask? = @decision == :ask
      def deny? = @decision == :deny
      def legacy? = @legacy

      # What the model gets for a deny (after the "[tool] Error: " prefix):
      # who decided, why, and not to route around it (or the voter's own
      # advice). A deny on an ask leads with the answer, the user's or a
      # parent agent's, or that nobody gave one, so it doesn't read as the
      # rule refusing.
      def deny_text
        reason = @reason.to_s.strip
        reason += "." unless reason.empty? || reason.match?(/[.!?]\z/)
        parts = if @note_first && @note
                  [@note, "It needed approval (#{decider}):", reason]
                else
                  ["#{DENIED} (#{decider}):", reason, @note || NOT_ASKED]
                end
        (parts << (@advice || DO_NOT_RETRY)).reject(&:empty?).join(" ")
      end

      # For the activity entry; an allowed ask notes how ("approved (repo)",
      # "approved earlier (session)"), one System 1 answered notes that and
      # carries the judgment (docs/guardrails.md, "System 1").
      def to_activity
        return system_one_activity if @decided_by == "system one"

        note = if allow? && @scope
                 "approved#{" earlier" if @decided_by == "approval"} (#{@scope})"
               end
        { rule: @rule, verdict: @decision.to_s, decided_by: @decided_by, scope: @scope, note: note }.compact
      end

      private

      # The auto-allow's activity: who decided, for how long, and the
      # judgment behind it (the p and the judgment's id), so a UI can show
      # why the call was never asked about.
      def system_one_activity
        facts = @judgment || {}
        p = facts[:p]
        activity = { rule: @rule, verdict: @decision.to_s, decided_by: @decided_by, scope: @scope,
                     note: p ? "auto-allowed by System 1 (p=#{format("%.2f", p.to_f)})" : "auto-allowed by System 1" }
        activity[:judgment_id] = facts[:id] if facts[:id]
        activity[:p] = p if p
        if facts[:via] == "message"
          activity.merge!(via: facts[:via], asked_p: facts[:asked_p],
                          note: "auto-allowed: you asked for it (System 1, p=#{format("%.2f", facts[:asked_p].to_f)})")
        end
        activity.compact
      end

      def decider
        return [("rule #{@rule}" if @rule), @source].compact.join(", ") if @rule || @source

        @voter || "hook"
      end

      def vote(decision, reason, decided_by:, rule: nil, source: nil)
        return false unless STRICTNESS.fetch(decision) > STRICTNESS.fetch(@decision) || takes_over?(decision, rule)

        @decision = decision
        @reason = reason.to_s.strip
        @rule = rule&.to_s
        @source = source&.to_s
        @decided_by = decided_by
        @voter = decided_by
        @legacy = false
        true
      end

      # A protected rule's ask over an unprotected one.
      def takes_over?(decision, rule)
        decision == :ask && ask? && Verdict.protected_rule?(rule) && !Verdict.protected_rule?(@rule)
      end
    end
  end
end
