# frozen_string_literal: true

require_relative "../pending_question"
require_relative "../plain_reply"
require_relative "../reply_for"

module Samagotchi
  module Web
    # What a thin client that named its surface (reply_for) gets as a wait's
    # +text+ when the turn left no reply to read: whole sentences, for a
    # voice that reads only +text+ aloud.
    module SpokenAnswer
      module_function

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

        "#{text}#{"." unless text.match?(/[.?!:…]\z/)} Choices: #{options.join(", ")}."
      end
    end
  end
end
