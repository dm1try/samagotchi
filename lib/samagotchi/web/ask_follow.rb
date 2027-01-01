# frozen_string_literal: true

require_relative "../continue_offer"
require_relative "../forwarded_turn"
require_relative "../known_input"
require_relative "../log"
require_relative "../projects"
require_relative "../reply_wait"
require_relative "../reply_wait/liveness"
require_relative "../session"
require_relative "../session_access/exchange/token"
require_relative "../session_inbox"
require_relative "spoken_answer"

module Samagotchi
  module Web
    # A thin client's answer that follows a forwarded message
    # (docs/thin-clients.md, When the message was forwarded): the turn the
    # client waited for passed the user's message on to another session
    # (Tools::Forward), so its answer says where the message went, with a
    # wait token for the turn that runs it there. The client waits again with
    # the answer's session_id and token, as for any timeout. The words are
    # chi's (SpokenAnswer.sent_to), never the forwarding turn's: a model may
    # write at length, or tell the user to go there for the answer that the
    # client is about to get.
    #
    # It only reads: ForwardedTurn says which turn, by the id its delivery
    # answered, and nothing is sent or retried here. One step: a followed
    # wait (Token's w) is never followed on. Only for an ask's reply_for
    # and only on the owner's routes (docs/internals/remote-sessions.md).
    # Included in AskRoutes, whose helpers answer.
    module AskFollow
      # GET /api/info's feature: an answer with reply_for follows a
      # forwarded message.
      FEATURE = "ask_follow"

      private

      # +json+, the answer of the finished wait +result+ in session +id+,
      # or the one that follows its turn's message: status timeout, the
      # target's session_id, turn_id and token, forwarded_from (+id+) and in
      # text where it went. The target waiting on an older question of the
      # user's is not followed (the message runs after the answer): +json+
      # with a text that says so.
      # @param result [ReplyWait::Result]
      # @param reply_for [ReplyFor, nil]
      # @return [Hash{Symbol => Object}]
      def follow(id, result, reply_for, json)
        return json unless reply_for && %i[done no_reply].include?(result.status)

        sent = ForwardedTurn.followable(Session.session_dir(id, state_dir: default_state_dir), result.turn_id) or return json
        session = session_access.show(sent.session)
        name = Projects.folder_name(session)
        said = SpokenAnswer.sent_to(name)
        return { **json, text: "#{said} #{SpokenAnswer.waits_first(name)}" } if other_question?(session, sent.turn)

        token = follow_token(session, sent.turn, reply_for)
        next_wait = ReplyWait::Result.new(status: :timeout, turn_id: sent.turn)
        { **wait_result_json(next_wait, session_access.parent_strategy(session.id), reply_for: reply_for),
          text: said, session_id: session.id, forwarded_from: id, token: token }
      rescue ArgumentError, SystemCallError, IOError => e # the target is gone or can't be read: the answer there is
        Log.warn(:web, "ask_follow_failed", session_id: id, to: sent&.session, msg: "#{e.class}: #{e.message}")
        json
      end

      # The wait for +turn+ alone. No question counts as reported
      # (question_id: nil): one the turn has asked already is its answer.
      def follow_token(session, turn, reply_for)
        start = session_access.prepare_wait(session.id, session: session, turn: turn, question_id: nil)
        target = ReplyWait::Target.wait_only(start, requested: turn).with(queued: true)
        SessionAccess::Exchange::Token.dump(session.id, target, reply_for: reply_for, followed: true)
      end

      # +json+, a followed wait's answer, its text in the name of the
      # session it comes from.
      def followed_json(json, id, turn, result, reply_for)
        session = result.session || session_access.show(id)
        name = Projects.folder_name(session)
        text = case result.status
               when :timeout then other_question?(session, turn) ? SpokenAnswer.waits(name) : SpokenAnswer.still_working(name)
               when :waiting_for_answer
                 asked = SpokenAnswer.question(result.question, reply_for)
                 asked ? SpokenAnswer.asks(name, asked) : json[:text]
               else SpokenAnswer.from(name, json[:text], result)
               end
        { **json, text: text }
      end

      # Whether +session+ waits on a question that isn't +turn+'s, which the
      # message waits behind: +turn+ hasn't begun. Not a step-limit one (a new message drops it),
      # nor one a worker that is gone left (the next one drops it).
      def other_question?(session, turn)
        pending = session.pending_question
        return false if pending.nil? || pending.kind.to_s == ContinueOffer::KIND

        live = ReplyWait::Liveness.new(session.id, state_dir: default_state_dir).worker_owned?
        return false unless session.waiting_question(live: live)

        dir = Session.session_dir(session.id, state_dir: default_state_dir)
        return false if ReplyWait.ended_turn?(session, session_dir: dir, turn: turn) || KnownInput.record(dir, turn)

        !ReplyWait.own_question?(session, turn, SessionInbox.waiting_input_data(dir, turn).nil?)
      end
    end
  end
end
