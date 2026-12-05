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

  # Edit what a session's file holds as its conversation, the rest of the
  # file as it was (no save, no new updated_at): the block gets the saved
  # messages (string keys) and returns the ones to keep. For a spec that
  # sets up a file as another writer (or a hand) left it.
  # @param state_dir [String, nil] the sessions folder (nil: the default one)
  def rewrite_saved_messages(id, state_dir: nil)
    require "samagotchi/session"
    state_dir ||= Samagotchi::Session.default_state_dir
    path = Samagotchi::Session.session_file(id, state_dir: state_dir)
    data = JSON.parse(File.read(path))
    data[Samagotchi::SessionMessages::KEY] = yield(saved_messages(id, state_dir: state_dir))
    File.write(path, "#{JSON.pretty_generate(data)}\n")
  end
end
