# frozen_string_literal: true

module Samagotchi
  # A provider's refusal to take images, remembered for one Engine's life, or
  # until a /model to that model forgets it (images are tried again).
  # The key is the model ref the turn used (including a served id), so another
  # model or a newly served model starts with no note. The turn thread writes
  # and vision readers take the note; the mutex makes that safe across threads.
  class VisionRefusalStore
    REASON = "the provider refused images"
    Note = Data.define(:reason, :at) do
      # When it refused, as the lines about it say it ("00:58").
      def clock = at.strftime("%H:%M")
    end

    def initialize
      @mutex = Mutex.new
      @notes = {}
    end

    def remember(key, at: Time.now)
      @mutex.synchronize { @notes[key] = Note.new(reason: REASON, at: at) }
    end

    def forget(key)
      @mutex.synchronize { @notes.delete(key) }
    end

    def [](key)
      @mutex.synchronize { @notes[key] }
    end
  end
end
