# frozen_string_literal: true

module Samagotchi
  # What a between-turn change of a session's messages read (Engine#messages_read):
  # the session, its list and that list's size then. Engine#replace_messages
  # puts the change in place only while the session still holds that list
  # at that size (a compare-and-swap under the event lock), so a change
  # made on a stale copy never puts back a list that loses what came in
  # meanwhile (a context note, a turn's end).
  MessagesRead = Data.define(:session, :list, :size) do
    def self.of(session)
      list = session&.messages
      new(session: session, list: list, size: Array(list).size)
    end

    # Whether +current+ (the Engine's session now) still holds the list read.
    def current?(current)
      !session.nil? && current.equal?(session) && current.messages.equal?(list) && Array(current.messages).size == size
    end
  end

  # A between-turn change found the session's messages changed since it
  # read them, or a turn running: nothing was put in place. The message is
  # the refusal the caller answers: the same words as a plugin's
  # ctx.conversation's for that case (Plugin::Conversation::WORDS[:changed],
  # which the plugin test kit loads without the Engine; a spec keeps the
  # two equal).
  class MessagesChanged < StandardError
    WORDS = "the conversation changed while this ran: nothing was saved; run it again"

    def initialize(message = WORDS) = super
  end
end
