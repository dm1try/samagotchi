# frozen_string_literal: true

# The answer-note bundle (spec fixture): one line after a completed turn, with
# the model's last answer.
class Plugin
  def register(chi)
    chi.on(:after_turn, priority: 90) do |event|
      answer = event[:messages].reverse.find { |message| message[:role] == "model" }
      event[:notify].call("answer: #{answer[:content]}") if answer && event[:status] == "completed"
    end
  end
end
