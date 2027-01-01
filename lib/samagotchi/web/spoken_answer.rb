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
      NOT_SENT = "Your message was not sent."
      QUESTION_CLOSED = "That question is no longer open. #{NOT_SENT}".freeze
      # A choice's number as it is dictated ("2" is a digit's).
      NUMBERS = %w[one two three four five six seven eight nine].freeze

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

      # The option the spoken +words+ name as a whole: its label, in any case
      # and with any end punctuation, or its number ("2", "two"). No number
      # when a label has one of its own: "2" may mean "2 bags" then.
      # @param question [PendingQuestion]
      # @return [String, nil] the option as it is; nil: words of their own
      def choice(question, words)
        options = Array(question.options)
        words = heard_as(words)
        return nil if words.empty?

        labels = options.map { |option| heard_as(option) }
        named = options.each_index.select { |index| labels[index] == words }
        return (options[named.first] if named.size == 1) if named.any?
        return nil if labels.any? { |label| label.match?(/\d/) || label.split.intersect?(NUMBERS) }

        number = words.match?(/\A[1-9]\z/) ? words.to_i : NUMBERS.index(words)&.succ
        options[number - 1] if number
      end

      def heard_as(text) = PlainReply.strip(text.to_s).downcase.split.join(" ").sub(/[[:punct:]\s]+\z/, "")
    end
  end
end
