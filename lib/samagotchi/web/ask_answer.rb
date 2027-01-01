# frozen_string_literal: true

require_relative "../client_id"
require_relative "../continue_offer"
require_relative "../reply_for"
require_relative "../reply_wait"
require_relative "../reply_wait/liveness"
require_relative "../reply_wait/target"
require_relative "../session"
require_relative "../session_access/ask"
require_relative "../session_access/exchange/token"
require_relative "ask_create"
require_relative "last_ask"
require_relative "spoken_answer"

module Samagotchi
  module Web
    # An ask of `last` whose words answer the question the owner just heard
    # (docs/thin-clients.md, The next message answers the question): the
    # question the newest answer asked (LastAsk.heard) is answered with them
    # instead of a message going out. One that waits but wasn't heard is
    # said first (AskRoutes#unheard_words), nothing sent.
    #
    # A request_id's words have one fate (LastAsk.sent), written before they
    # go out: a retry waits for what they led to, or tries the same answer
    # again. It never makes a message of an answer, nor an answer of a
    # message. Only an owner's ask with reply_for gets here. Included in
    # AskRoutes, whose helpers answer.
    module AskAnswer
      # GET /api/info's feature.
      FEATURE = "ask_last_answers"
      # The most seconds the answer's post may take (a live worker's reply).
      POST_SECONDS = 8.0

      private

      # The answer to an ask of `last` whose words answer a question; nil
      # for an ordinary ask.
      # @param asked_at [Time] when the request came in
      # @param deadline [Numeric] ask_clock's seconds the call ends by
      def answer_heard(req, prompt, client_id, options, reply_for, asked_at, deadline)
        return nil if ClientId.parent_line?(client_id)

        turn = ask_turn_id(options[:request_id])
        # One at a time per request_id: a retry beside its first try waits for it.
        sent = AskCreate.locked(turn) do
          known = turn && LastAsk.sent(turn, state_dir: default_state_dir)
          next known if known && (known.question.nil? || !known.went.nil?)

          known ||= heard_question(turn, prompt, client_id, reply_for)
          known && send_answer(turn, known, prompt, reply_for, asked_at)
        end
        case sent
        when nil then nil
        when SessionAccess::Ask::Refused then answer_refused(sent)
        else
          return nil if sent.question.nil?
          return error_response(409, "question_not_pending", SpokenAnswer::QUESTION_CLOSED, session_id: sent.session) unless sent.went

          seconds = [options[:timeout], deadline - ask_clock].min.clamp(SessionAccess::Ask::MIN_SLICE..)
          token_wait_response(req, sent.session, sent.token, seconds, **options.slice(:request_id))
        end
      end

      # The heard question as what these words answer. nil, an ordinary ask,
      # for a command, a retry of a turn the last session ran, and words that
      # aren't one of a step-limit question's options. A question that no
      # longer waits is still meant: the words were for it.
      # @return [LastAsk::Sent, nil]
      def heard_question(turn, prompt, client_id, reply_for)
        heard = LastAsk.heard(state_dir: default_state_dir) if reply_for && !runs_as_command?(prompt, client_id)
        return nil if heard.nil?

        last = LastAsk.recorded(state_dir: default_state_dir)
        return nil if turn && last && LastAsk.ran?(last, turn, state_dir: default_state_dir)

        question = open_question(heard)
        return nil if question && SpokenAnswer.question(question, reply_for).nil?
        return nil if question&.kind.to_s == ContinueOffer::KIND && SpokenAnswer.choice(question, prompt).nil?

        LastAsk::Sent.new(session: heard.session, question: heard.question)
      end

      # +asked+'s question while it waits for an answer.
      # @param asked [LastAsk::Heard, LastAsk::Sent]
      # @return [PendingQuestion, nil]
      def open_question(asked)
        session = session_access.show(asked.session)
        pending = session.pending_question
        return nil unless pending && pending.id.to_s == asked.question

        pending if session.waiting_question(live: ReplyWait::Liveness.new(session.id, state_dir: default_state_dir).worker_owned?)
      rescue ArgumentError # degrade-ok: the session is gone, and its question
        nil
      end

      # The words posted as the answer, their fate kept (LastAsk.remember):
      # with the wait for what follows before they go out, then whether they
      # went in. The worker takes the first answer to a question, so a second
      # one (the browser's, another phone's) comes back as not pending. Of a
      # try whose end wasn't known (Refused), that one may be ours: what came
      # of the question is the answer to its retry.
      # @return [LastAsk::Sent, SessionAccess::Ask::Refused] Refused: not in,
      #   the question may still be open; the same request_id tries again
      def send_answer(turn, sent, prompt, reply_for, asked_at)
        state = { state_dir: default_state_dir }
        posted = tried = !sent.token.nil?
        if (question = open_question(sent))
          unless tried
            sent = sent.with(token: answer_token(sent, reply_for))
            LastAsk.remember(turn, sent, **state)
          end
          choice = SpokenAnswer.choice(question, prompt)
          ask = SessionAccess::Ask.new(session_access, exchange: plain_exchange)
          posted = ask.post_answer(sent.session, sent.question, Array(choice), (prompt unless choice), nil, POST_SECONDS)
          return posted if posted.is_a?(SessionAccess::Ask::Refused)

          posted ||= tried
        end
        sent = sent.with(went: posted)
        LastAsk.remember(turn, sent, **state)
        if posted
          @hub&.resolve_question(sent.session, question_id: sent.question)
          LastAsk.record(sent.session, asked_at: asked_at, **state)
        else
          LastAsk.unhear(sent.question, **state)
        end
        sent
      end

      # The wait for what follows the answer, read before it goes in.
      def answer_token(sent, reply_for)
        start = session_access.prepare_wait(sent.session, question_id: sent.question)
        SessionAccess::Exchange::Token.dump(sent.session, ReplyWait::Target.answer(start), reply_for: reply_for)
      end

      ANSWER_REFUSALS = { late: [504, "worker_timeout"], not_live: [503, "not_live"], invalid_answer: [400, "invalid_answer"],
                          stale_worker: [501, "not_supported"] }.freeze

      def answer_refused(refused)
        status, code = ANSWER_REFUSALS.fetch(refused.kind, [502, "bridge_error"])
        error_response(status, code, refused.message, session_id: refused.session_id)
      end
    end
  end
end
