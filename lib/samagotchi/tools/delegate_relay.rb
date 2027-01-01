# frozen_string_literal: true

require "securerandom"

require_relative "../session"
require_relative "../bridge_client"
require_relative "../worker_link"
require_relative "../relay"
require_relative "../guardrails/approval"
require_relative "../guardrails/parent_policy"
require_relative "../log"
require_relative "../question_answer"

module Samagotchi
  # Loaded on first use (a require cycle otherwise; see delegate.rb).
  autoload :SessionManager, File.expand_path("../session_manager", __dir__)
  # Loaded on the first relay (the bundle test kit's load budget).
  autoload :UnansweredLimit, File.expand_path("../unanswered_limit", __dir__)

  module Tools
    # A child's approval, met by DelegateWait, reopened as the parent's own
    # (the approval relay): the parent's user answers it in the UI they are
    # in, the child takes the answer after asking the parent's Bridge for it
    # (RelayVerifier), and the parent's model sees only the outcome line.
    # Runs on the parent's turn thread, which blocks in the parent's
    # question flow until the card is answered, dismissed, closed by its
    # watch (the child's question ended first, or its worker went) or by the
    # limit of the parent's turn (UnansweredLimit), or the turn is stopped.
    # Only the child's desk decides its question: a card's own limit leaves it open.
    module DelegateRelay
      # How often the card's watch looks at the child.
      WATCH_EVERY = 0.5

      # How often a wait looks at the parent's other children for approvals
      # to relay. A look reads the children's own session files; the listing
      # of the children behind it is re-made every Others::RE_LIST_AFTER.
      OTHERS_EVERY = 2.0

      # How long a card that closed at the child's own limit waits for the
      # child's question to close too: both clocks look at it a few times a
      # second, so the card's may be the first.
      CHILD_CLOSES_WITHIN = 2.0
      CHILD_CLOSES_EVERY = 0.1

      # What happened to one relayed approval.
      # @!attribute line [String] the outcome line for the tool result
      # @!attribute stopped [Boolean] the parent's turn was stopped
      # @!attribute left_open [Boolean, nil] nobody answered here, and the
      #   child waits for the user with no limit of its own
      Outcome = Struct.new(:line, :stopped, :left_open, keyword_init: true)

      module_function

      # Kinds a relay may carry.
      HOOK_KIND = "hook"

      # The outcome when the child's question is no longer pending: answered,
      # dismissed or stopped there.
      CLOSED_ON_CHILD = "closed on the child"
      # Ends every outcome below where nobody answered: without it a parent
      # ran the refused call itself (tested word for word). Once per result
      # (DelegateWait.with_outcomes).
      LEAVE_IT = ". Do not run it yourself or delegate it again in this turn: go on with the work that does not need it, " \
                 "and end your reply with what waits for the user"
      # The outcomes when nobody answered: the child's question closed so;
      # that question was itself a card for one further down, which may be open
      # still; only the card closed (or wasn't opened), the child's question
      # waiting for good, or closing by its own limit.
      NOT_RUN = "nobody answered in time; the call was not run#{LEAVE_IT}"
      CARD_GONE = "nobody answered in time there; its own delegate's question may still wait for the user#{LEAVE_IT}"
      STILL_OPEN = "nobody answered here; it still waits for the user on the child#{LEAVE_IT}"
      # These two are read later too, in a result that has the child's reply:
      # true before and after the child's limit.
      CLOSES_THERE = "nobody answered here; the child closes it by itself if nobody answers there#{LEAVE_IT}"
      NOT_SHOWN = "not shown here, as nobody answers in this turn; the child closes it by itself if nobody answers there#{LEAVE_IT}"
      WORKER_GONE = "not delivered (the child's worker is gone)"

      # @param relay [#open_question, #relay_desk, #unanswered_minutes] Peers#relay
      # @param strategy [Guardrails::ParentPolicy::Strategy] the child's
      #   (ParentPolicy.for_session(child))
      # @return [Boolean] a relay can take this question
      # @param child_id [String, nil] the asking child: a hook's question
      #   already answered on one of this parent's relays
      #   (RelayDesk#settled?) isn't relayed again; an approval is (as before
      #   P4: a refused or undelivered answer is offered again)
      def relayable?(relay, question, strategy:, child_id: nil)
        return false if relay.nil? || !relay?(question, strategy: strategy)
        return true unless child_id && question.kind.to_s == HOOK_KIND

        !relay.relay_desk.settled?(child_id, question.id)
      end

      # Whether a delegate's question goes to the parent's user rather than
      # its model: every approval, and a hook's question the parent can't
      # usefully answer under the child's strategy
      # (Guardrails::ParentPolicy.parent_decides?). The one place that says
      # which kinds the relay carries: the wait (DelegateWait.call), the
      # look at the other children (Others#waiting) and the delegate
      # reports (ChildReports) all ask it.
      def relay?(question, strategy:)
        return false unless question.is_a?(PendingQuestion)

        case question.kind.to_s
        when Guardrails::Approval::KIND then true
        when HOOK_KIND then !Guardrails::ParentPolicy.parent_decides?(question, strategy: strategy)
        else false
        end
      end

      # Relay the child's pending approval and wait until it settles.
      # @param more [Integer] other delegates' approvals waiting behind it
      # @return [Outcome]
      def call(child_id, question, relay:, state_dir:, more: 0)
        child = Session.load(child_id, state_dir: state_dir)
        qid = question.id.to_s
        desk = relay.relay_desk
        relay_id = desk.open(child_id: child_id, child_question_id: qid)
        client = WorkerLink.client(child_id, session_dir: Session.session_dir(child_id, state_dir: state_dir))
        post(client, "opened", relay_id, qid)
        Log.info(:turn, "relay_opened", child: child_id[0, 8], id: qid)

        fields = Relay.card(child, question, relay_id: relay_id, more: more, minutes: relay.unanswered_minutes)
        # Only an answer to this very card is passed on (Approval.own_answer).
        card_id = SecureRandom.uuid
        answer = relay.open_question({ id: card_id, **fields }, watch: watch(child_id, qid, state_dir, client: client, relay_id: relay_id))
        answer = Guardrails::Approval.own_answer(answer, card_id)
        settle(answer, fields, label: label(question), client: client, desk: desk, relay_id: relay_id, qid: qid,
                        child_id: child_id, child_limit: question.closes_after)
      ensure
        # A relay that failed before it settled closes, so the desk (which
        # prunes only settled ones) keeps none open; a settled one stays.
        desk&.close(relay_id) if relay_id
      end

      # Closes the card when the child's question is no longer pending (it
      # was answered or cancelled there, or nobody answered it in time) or its
      # worker is gone.
      def watch(child_id, qid, state_dir, client:, relay_id:)
        lambda do
          unless WorkerLink.resolve(Session.session_dir(child_id, state_dir: state_dir), unlink: false).worker_owned?
            next "child_gone"
          end

          pending = Session.load(child_id, state_dir: state_dir).pending_question
          next if pending && pending.id.to_s == qid

          # The same reason as an own card's, so the card says the same.
          unanswered?(post(client, "closed", relay_id, qid, reason: "answered_on_child")) ? UnansweredLimit::REASON : "answered_on_child"
        rescue ArgumentError
          "child_gone"
        end
      end

      # Record the parent's answer, tell the child, and say what came of it.
      # @param label [String] the outcome line's start (#label)
      # @param child_limit [Integer, nil] the child's question's own closes_after
      def settle(answer, fields, label:, client:, desk:, relay_id:, qid:, child_id:, child_limit: nil)
        hops = Array(fields.dig(:relay, :chain)).size
        if answer.is_a?(Hash) && answer[:error] == "cancelled"
          desk.close(relay_id)
          # Shown (it has an id) for as long as the child's own question is.
          closing = answer[:id] && child_limit && child_limit == fields[:closes_after]
          still = answer[:id] ? CLOSES_THERE : NOT_SHOWN
          still = STILL_OPEN unless child_limit
          return closed(answer[:reason].to_s, label, client: client, relay_id: relay_id, qid: qid, closing: closing,
                                                     hops: hops, still: still)
        end

        dismissed = !answer.is_a?(QuestionAnswer)
        by = answer.is_a?(QuestionAnswer) && answer.parent_agent? ? "parent_agent" : "user"
        desk.record(relay_id, selected_indices: dismissed ? [] : answer.selected_indices,
                              freeform: dismissed ? nil : answer.freeform, dismissed: dismissed, by: by)
        response = post(client, "answered", relay_id, qid)
        Outcome.new(line: line(label, delivered(response, answer, fields, dismissed, child_id, hops: hops)), stopped: false)
      end

      # @param hops [Integer] how far down the question is (Relay.card's chain)
      # @param closing [Boolean] the child's question reached its own limit too
      # @param still [String] the outcome while that question is open
      def closed(reason, label, client:, relay_id:, qid:, hops: 1, closing: false, still: STILL_OPEN)
        case reason
        when "answered_on_child" then Outcome.new(line: line(label, CLOSED_ON_CHILD), stopped: false)
        when "child_gone" then Outcome.new(line: line(label, WORKER_GONE), stopped: false)
        when UnansweredLimit::REASON
          response = ended_on_child(client, relay_id, qid, closing: closing)
          outcome = nobody_answered(response, hops: hops, still: still)
          Outcome.new(line: line(label, outcome), stopped: false, left_open: outcome == STILL_OPEN)
        else
          # A Stop: the child's question stays open there.
          post(client, "closed", relay_id, qid, reason: "stopped")
          Outcome.new(line: line(label, "still open (your turn was stopped)"), stopped: true)
        end
      end

      # Tells the child that the card closed, again until its question closed
      # too when that is due (+closing+).
      # @return [BridgeClient::Response, nil]
      def ended_on_child(client, relay_id, qid, closing:)
        give_up = monotonic + CHILD_CLOSES_WITHIN
        loop do
          response = post(client, "closed", relay_id, qid, reason: "closed")
          return response unless closing && response&.status == 200 && monotonic < give_up

          sleep(CHILD_CLOSES_EVERY)
        end
      end

      def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # The outcome of a card nobody answered, from what the child says of its
      # question now: the user may have answered it there meanwhile.
      # @param response [BridgeClient::Response, nil] to "closed"
      def nobody_answered(response, hops:, still:)
        return WORKER_GONE unless response

        case response.status
        when 200 then still
        when 409 then over_on_child(response, hops: hops)
        else "nobody answered here; the child could not be asked (#{response.json&.fetch("error", nil) || response.status})#{LEAVE_IT}"
        end
      end

      # The outcome when the child's question is no longer pending (409).
      def over_on_child(response, hops:)
        return CLOSED_ON_CHILD unless unanswered?(response)

        hops > 1 ? CARD_GONE : NOT_RUN
      end

      # Whether the child says that nobody answered its question in time
      # (QuestionDesk#not_pending_body; an older child doesn't say).
      def unanswered?(response) = response&.status == 409 && response.json&.fetch("unanswered", nil) == true

      # The outcome of an answer the child was told about.
      def delivered(response, answer, fields, dismissed, child_id, hops:)
        return WORKER_GONE unless response

        # The child's Bridge asked for a secret this worker didn't send (one
        # from before the child's chi): not the child's guardrails refusing.
        return "not delivered (#{BridgeSecret.refused(child_id)})" if response.secret_refused?

        hook = fields[:kind] == HOOK_KIND
        case response.status
        when 200
          # A dismissed hook question: the hook decides what no answer means.
          return dismissed ? "dismissed" : answer.selected.join(", ") if hook

          dismissed ? "dismissed (denied)" : verdict(answer, fields)
        when 409 then over_on_child(response, hops: hops)
        when 403
          "refused by the child (a parent agent may not #{hook ? "pick it" : "allow it"}); it waits for the user there"
        else "not delivered (#{response.json&.fetch("error", nil) || response.status})"
        end
      end

      # allowed once / allowed for its session / denied ("why")
      def verdict(answer, fields)
        scopes = Array(fields.dig(:approval, :scopes))
        index = answer.selected_indices.first
        if index && index < scopes.size
          return case scopes[index].to_s
                 when "once" then "allowed once"
                 when "session" then "allowed for the delegate's session"
                 when "repo" then "allowed in this repo or directory"
                 when "rule" then "allowed by rule #{fields.dig(:approval, :rule)}"
                 else "allowed"
                 end
        end

        why = answer.freeform.to_s.strip
        why.empty? ? "denied" : "denied (#{why.inspect})"
      end

      # One relayed question's outcome line: #label → +outcome+.
      def line(label, outcome) = "#{label} → #{outcome}"

      # What an outcome line starts with: "hook question relayed to your
      # user: Cost cap", "approval relayed to your user: execute: git push".
      # @param question [PendingQuestion] the child's
      def label(question)
        "#{question.kind.to_s == HOOK_KIND ? "hook question" : "approval"} relayed to your user: #{what(question)}"
      end

      # What a relayed question is about, as its card has it (Relay.card): a
      # hook's header as the asking hook gave it (kept down a chain: a relay
      # of a relay), else its hook; an approval's call (#what_text).
      # @param question [PendingQuestion] the child's
      def what(question)
        return what_text(Guardrails::ApprovalFacts.from_h(question.approval)) unless question.kind.to_s == HOOK_KIND

        inner = symbolized(question.relay, nil)
        header = (inner ? inner[:header] : question.header).to_s
        header.empty? ? question.hook.to_s : header
      end

      def symbolized(value, none = {})
        value.is_a?(Hash) ? Relay.deep_symbolize(value) : none
      end

      # execute: git push origin main
      # @param facts [Guardrails::ApprovalFacts, nil] the saved card's
      def what_text(facts)
        facts ||= Guardrails::ApprovalFacts.new
        tool = facts.label || facts.tool || "tool"
        what = facts.command || Array(facts.paths).join(", ")
        what = facts.args.to_s if what.to_s.empty?
        what.to_s.empty? ? tool.to_s : "#{tool}: #{what}"
      end

      # The parent's other running children, while it waits on one (D2):
      # their approvals are relayed too, oldest first, one card at a time.
      # Each outcome is kept for that child's next DelegateWait result
      # (DelegateWait.relayed_outcomes). Every question is relayed once per
      # wait.
      #
      # The listing of every session behind the children is the costly part
      # (a busy machine saves hundreds), so the set is listed once per
      # RE_LIST_AFTER and kept; the looks between listings read only the
      # children's own session files, so a question that appears between two
      # of them is relayed at the next look. A child made during the wait is
      # seen at the next re-listing; one deleted since drops out on its own
      # (a failed load reads as no question).
      class Others
        # How often the parent's children are re-listed, in seconds. The set
        # cannot grow through the delegate tool or /fork while the parent's
        # turn is blocked in the wait (both run between turns), but an
        # anytime command (/btw keep) forks a child mid-turn; this bounds
        # how long a wait keeps a set it no longer has.
        RE_LIST_AFTER = 20.0

        # @param parent_id [String]
        # @param except [String] the child waited on (its own approvals come
        #   through ReplyWait)
        # @param on_outcome [#call] (child_id, Outcome)
        def initialize(parent_id:, except:, relay:, state_dir:, on_outcome:, every: OTHERS_EVERY)
          @parent_id = parent_id
          @except = except
          @relay = relay
          @state_dir = state_dir
          @on_outcome = on_outcome
          @every = every
          @done = {}
          @next_at = 0.0
          @children = nil
          @relist_at = 0.0
        end

        # Relay the oldest waiting approval of another child, if any (a
        # ReplyWait interject). Throttled to one look every +every+ s.
        def poll
          return if monotonic < @next_at

          @next_at = monotonic + @every
          waiting = self.waiting
          return if waiting.empty?

          child_id, question = waiting.first
          @done[question.id.to_s] = true
          outcome = DelegateRelay.call(child_id, question, relay: @relay, state_dir: @state_dir, more: waiting.size - 1)
          @on_outcome.call(child_id, outcome)
          # The next one, if any, right after.
          @next_at = 0.0
        end

        # Other children's approvals not yet relayed in this wait.
        # @return [Integer]
        def count = waiting.size

        # @return [Array<Array(String, PendingQuestion)>] [child id, pending question],
        #   oldest question first
        def waiting
          refresh_children!
          @children.filter_map { |child_id| pending_of(child_id) }.sort_by { |_, pending| pending.created_at.to_s }
        end

        private

        # The parent's children's ids (newest first), listed once per
        # RE_LIST_AFTER: SessionManager.fleet is the one full listing (every
        # session's file); the looks between listings ask each child's own
        # file instead (#pending_of).
        def refresh_children!
          now = monotonic
          return if @children && now < @relist_at

          @children = SessionManager.fleet(state_dir: @state_dir).children_ids(@parent_id)
          @relist_at = now + RE_LIST_AFTER
        end

        # A child's pending question the relay may carry: nil when it is the
        # child waited on, its worker is gone (a question a dead worker saved
        # waits for no one), it has none with an id, its id is already
        # relayed in this wait, or the question is not the parent's to answer
        # (DelegateRelay.relay?). The read takes no messages: the question
        # and the strategy are session fields, and a long delegate's
        # conversation can be megabytes.
        def pending_of(child_id)
          return nil if child_id == @except
          return nil unless WorkerLink.resolve(Session.session_dir(child_id, state_dir: @state_dir),
                                               unlink: false).worker_owned?

          child = Session.load(child_id, state_dir: @state_dir, messages: false)
          pending = child.pending_question
          return nil unless pending&.id && !@done[pending.id.to_s]
          return nil unless DelegateRelay.relayable?(@relay, pending, strategy: Guardrails::ParentPolicy.for_session(child),
                                                                    child_id: child_id)

          [child_id, pending]
        rescue ArgumentError
          nil
        end

        def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      # @return [BridgeClient::Response, nil] nil when the child's worker
      #   can't be reached
      def post(client, action, relay_id, qid, **extra)
        return nil unless client

        client.relay(action: action, relay_id: relay_id, question_id: qid, **extra)
      rescue SystemCallError, IOError => e
        Log.info(:turn, "relay_post_failed", action: action, error: e.class.name)
        nil
      end
    end
  end
end
