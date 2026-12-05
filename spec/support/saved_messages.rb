# frozen_string_literal: true

# What a session's file holds as its conversation, the way chi reads it
# back (SessionMessages.read): string keys, as written. A spec checking what
# #save wrote asks this rather than parsing <id>.json for its "messages",
# so it keeps passing wherever the messages are kept. Included in every
# example group by spec_helper; it loads its part of lib/ when called.
module SpecSavedMessages
  # @param state_dir [String, nil] the sessions folder (nil: the default one)
  # @return [Array<Hash>]
  def saved_messages(id, state_dir: nil)
    require "samagotchi/session"
    state_dir ||= Samagotchi::Session.default_state_dir
    Samagotchi::SessionMessages.read(Samagotchi::Session.session_file(id, state_dir: state_dir))
  end
end
