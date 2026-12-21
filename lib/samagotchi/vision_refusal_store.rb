# frozen_string_literal: true

module Samagotchi
  # A provider's refusal to take images, remembered for one Engine's life.
  # The key is the model ref the turn used (including a served id), so another
  # model or a newly served model starts with no note. The turn thread writes
  # and vision readers take the note; the mutex makes that safe across threads.
  class VisionRefusalStore
    REASON = "the provider refused images"
    Note = Data.define(:reason, :at)

    def initialize
      @mutex = Mutex.new
      @notes = {}
    end

    def remember(key, at: Time.now)
      @mutex.synchronize { @notes[key] = Note.new(reason: REASON, at: at) }
    end

    def [](key)
      @mutex.synchronize { @notes[key] }
    end
  end
end
