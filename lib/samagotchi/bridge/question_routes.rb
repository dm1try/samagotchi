# frozen_string_literal: true

require_relative "../guardrails/approvals"
require_relative "../log"
require_relative "../question_desk"
require_relative "../relay_verifier"
require_relative "../relay_watcher"
require_relative "../session"
require_relative "../system_one/approval_label"
require_relative "../system_one/log"
require_relative "../system_one/runs"

module Samagotchi
  class Bridge
    # The routes that answer, dismiss or relay the pending question, and
    # System 1's "that was wrong" label (POST answer, question/dismiss,
    # relay, relay/status, guardrails/wrong; Bridge::ROUTES). Mixed into
    # Bridge (#parse_json, #fetched, #deadline_valid?, #expired?,
    # #deadline_passed, BAD_DEADLINE, @question_desk, @engine, @state_dir,
    # @session_id, @mutex, @relay_watchers).
    module QuestionRoutes
      # What a parent's relay may say about this session's approval
      # (BridgeClient#relay): opened and closed only change how the question
      # shows (QuestionDesk#annotate); answered makes this worker ask the
      # parent for the answer (RelayVerifier). Like every Bridge route, this
      # request requires the Bridge's secret.
      RELAY_ACTIONS = %w[opened closed answered].freeze
      # Why a relay closed, as a parent says it; anything else is "closed".
      RELAY_CLOSE_REASONS = %w[stopped closed child_gone answered_on_child].freeze

      private

      # Answer the pending question. A past +deadline+ (see #handle_post_turn):
      # 408 deadline_passed, and the question stays open. An answer takes no
      # event hold, so it is checked right before it is recorded.
      def handle_answer(session_id, body)
        parsed = parse_json(body)
        unless parsed.is_a?(Hash)
          return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }]
        end

        qid = fetched(parsed, "id")
        selected = fetched(parsed, "selected")
        freeform = fetched(parsed, "freeform")
        # chi answer's marker: a parent agent, held to this worker's
        # Guardrails::ParentPolicy (QuestionDesk::Refused). Not a boundary:
        # any local process may post here, with or without it.
        client_id = fetched(parsed, "client_id")
        if qid.to_s.strip.empty?
          return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "id required" }]
        end

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)
        return deadline_passed("answer") if expired?("answer_expired", deadline, sid: session_id, id: qid)

        begin
          result = @question_desk.answer(id: qid, selected: selected, freeform: freeform, client_id: client_id)
          [{}, 200, { status: "answered", session_id: session_id, answer: result.to_h }]
        rescue QuestionDesk::NotPending => e
          # Another client answered first, or the question was cancelled.
          [{}, 409, { error: "question_not_pending", detail: e.message }]
        rescue QuestionDesk::Refused => e
          Log.info(:bridge, "parent_answer_refused", sid: session_id, id: qid, reason: e.reason)
          [{}, 403, { error: "parent_answer_refused", reason: e.reason.to_s, detail: e.detail }]
        rescue ArgumentError => e
          [{}, 400, { error: "invalid_answer", detail: e.message }]
        end
      end

      # POST /session/:id/guardrails/wrong {id}: append a false-allow label
      # only for this session's System 1 auto-allow. Unknown ids are not
      # distinguishable from judgments belonging to another session.
      def handle_system_one_wrong(session_id, body)
        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        judgment_id = fetched(parsed, "id").to_s.strip
        return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "id required" }] if judgment_id.empty?

        log = SystemOne::Log.new(dir: Guardrails::Approvals.dir_for(@state_dir))
        entry = log.entries.find do |judgment|
          judgment["id"] == judgment_id &&
            judgment["session_id"] == session_id &&
            judgment["decision"] == "auto"
        end
        return [{}, 404, { error: "unknown_judgment" }] unless entry
        return [{}, 200, { status: "labelled", id: judgment_id }] if entry["answer"] == "should_have_asked"
        return [{}, 409, { error: "already_labelled" }] unless entry["answer"].nil?
        return [{}, 500, { error: "label_failed", detail: "could not write the System 1 label" }] unless log.label(judgment_id, "should_have_asked")

        SystemOne::ApprovalLabel.save(SystemOne::Runs.for_sessions_dir(@state_dir), judgment_id, SystemOne::ApprovalLabel::WRONG)
        [{}, 200, { status: "labelled", id: judgment_id }]
      end

      # POST /session/:id/relay {action, relay_id, question_id}. 200, 409 (no
      # longer pending, or another relay's), 403 refused (a parent agent's
      # allow), 422 relay_unverified, 400 a bad request.
      def handle_relay(session_id, body)
        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        action, relay_id, qid = %w[action relay_id question_id].map { |key| fetched(parsed, key).to_s }
        unless RELAY_ACTIONS.include?(action) && !relay_id.empty? && !qid.empty?
          return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "action (opened, closed, answered), relay_id and question_id required" }]
        end

        case action
        when "opened" then relay_opened(qid, relay_id)
        when "closed"
          reason = fetched(parsed, "reason").to_s
          relay_closed(qid, relay_id, RELAY_CLOSE_REASONS.include?(reason) ? reason : "closed")
        else
          RelayVerifier.new(question_desk: @question_desk, state_dir: @state_dir, session_id: session_id)
                       .answer(relay_id: relay_id, question_id: qid)
        end
      end

      # Dismiss the pending question (an empty answer at a terminal): the
      # tool returns without an answer and every UI gets :question_cancelled.
      # Only the question the client saw, and only while nobody has answered
      # it: QuestionDesk#cancel checks both under the question lock. A past
      # +deadline+ (dismissing an approval denies it): 408, as for an answer.
      # Returns [headers, status, body].
      def handle_dismiss_question(session_id, body)
        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        qid = fetched(parsed, "id").to_s
        return [{ "Allow" => "POST" }, 400, { error: "missing_fields", detail: "id required" }] if qid.strip.empty?

        deadline = fetched(parsed, "deadline")
        return BAD_DEADLINE unless deadline_valid?(deadline)
        return deadline_passed("dismissal") if expired?("dismiss_expired", deadline, sid: session_id, id: qid)

        begin
          dismissed = @question_desk.cancel("dismissed", id: qid)
        rescue QuestionDesk::NotDismissable => e
          # A step-limit question: its answer is Continue or Stop.
          return [{}, 409, { error: "not_dismissable", detail: e.message }]
        end
        return [{}, 409, { error: "question_not_pending", detail: "no pending question #{qid}" }] unless dismissed

        [{}, 200, { status: "dismissed", id: qid, session_id: @session_id }]
      end

      # POST /session/:id/relay/status {relay_id}: what this (the parent's)
      # worker's relay holds, for the child that verifies an answer
      # (RelayVerifier). Read-only; like every Bridge route, it requires the
      # Bridge's secret. 404 for an unknown id.
      def handle_relay_status(_session_id, body)
        parsed = parse_json(body)
        return [{ "Allow" => "POST" }, 400, { error: "invalid_json" }] unless parsed.is_a?(Hash)

        relay = @engine.relay_desk.status(fetched(parsed, "relay_id").to_s)
        return [{}, 404, { error: "unknown_relay" }] unless relay

        [{}, 200, relay]
      end

      # A parent's relay card for +qid+ opened: the question says so (the
      # child's card and lists show where else it can be answered).
      def relay_opened(qid, relay_id)
        parent_id = begin
          Session.load(@session_id, state_dir: @state_dir).parent_id
        rescue ArgumentError
          nil
        end
        return [{}, 422, { error: "relay_unverified", detail: "this session has no parent" }] unless parent_id

        marker = { parent_id: parent_id, parent_short: parent_id[0, 8], relay_id: relay_id }
        return [{}, 409, { error: "question_not_pending", detail: "no pending question #{qid}" }] unless @question_desk.annotate(qid, relayed_to: marker)

        Log.info(:bridge, "relay_opened", sid: @session_id, id: qid, parent: parent_id[0, 8])
        watch = RelayWatcher.start(question_desk: @question_desk, question_id: qid, relay_id: relay_id,
                                   parent_dir: Session.session_dir(parent_id, state_dir: @state_dir))
        @mutex.synchronize { @relay_watchers = (@relay_watchers || []).select(&:alive?) << watch }
        [{}, 200, { status: "opened", question_id: qid }]
      end

      # The parent's relay card closed unanswered: the mark goes, if it is
      # still that relay's. 200: the question is open here (also when the mark
      # was gone already, or never came). 409: it isn't (or another relay has
      # it), with unanswered: true when nobody answered it in time.
      def relay_closed(qid, relay_id, reason)
        pending = @question_desk.pending
        return relay_question_over(qid) unless pending && pending.id.to_s == qid

        relay = pending.relayed_to
        # both-keys: a nested hash, symbols when made and strings after a reload
        unless relay.nil? || (relay[:relay_id] || relay["relay_id"]).to_s == relay_id
          return [{}, 409, { error: "question_not_pending", detail: "no question #{qid} relayed by #{relay_id}" }]
        end
        return relay_question_over(qid) unless @question_desk.annotate(qid, relayed_to: nil, reason: reason)

        Log.info(:bridge, "relay_closed", sid: @session_id, id: qid, reason: reason)
        [{}, 200, { status: "closed", question_id: qid }]
      end

      def relay_question_over(qid)
        body = { error: "question_not_pending", detail: "no pending question #{qid}" }
        body[:unanswered] = true if @question_desk.unanswered?(qid)
        [{}, 409, body]
      end
    end
  end
end
