# frozen_string_literal: true

require_relative "../parent_report"
require_relative "../pending_question"
require_relative "../plain_reply"
require_relative "../reply_for"

module Samagotchi
  module Web
    # What a thin client that named its surface (reply_for) gets as a wait's
    # +text+ when the turn left no reply to read, or the reply is another
    # session's (AskFollow: +name+ is its folder's): whole sentences, for a
    # voice that reads only +text+ aloud.
    module SpokenAnswer
      module_function

      def sent_to(name) = "Sent to #{name}."
      def waits_first(name) = "#{name} waits for your answer to another question first."
      def waits(name) = "#{name} waits for your answer to another question."
      def still_working(name) = "#{name} is still working."
      def asks(name, question) = "#{name} asks: #{question}"

      # What +name+'s turn came to: its +text+, else how it ended (#ended).
      def from(name, text, result) = "From #{name}: #{text.to_s.strip.empty? ? ended(result) : text}"

      # +text+ with an end, so another sentence can follow; nil for none.
      def sentence(text)
        text = text.to_s.strip
        return if text.empty?

        text.match?(/[.?!:…]\z/) ? text : "#{text}."
      end

      # How a wait with no text ended: ParentReport's words without what
      # follows them there (a command to type).
      def ended(result)
        words = case result.status
                when :done then ParentReport.no_reply_line(ReplyWait::Result.new(status: :no_reply, outcome: "completed"))
                when :no_reply then ParentReport.no_reply_line(result).split("; ").first
                when :stopped then "the session was stopped"
                when :worker_gone then "its worker is gone"
                else "its worker failed"
                end
        "#{words}."
      end

      # +question+ and its choices in words, nil for one only a full screen
      # answers (ReplyFor.full_screen?) and for none.
      # @param question [PendingQuestion, nil]
      # @param reply_for [ReplyFor]
      def question(question, reply_for)
        return nil if question.nil? || ReplyFor.full_screen?(question)

        said = ->(words) { (reply_for.plain? ? PlainReply.strip(words.to_s) : words.to_s).strip }
        text = said.call(question.question)
        options = Array(question.options).map(&said)
        return text if options.empty?

        "#{sentence(text)} Choices: #{options.join(", ")}."
      end
    end
  end
end
