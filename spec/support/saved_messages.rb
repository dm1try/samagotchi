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

  # What SessionMessages.load returns for inline +messages+ (string keys):
  # a stub's answer, to prove a reader takes its messages from there.
  def inline_loaded(messages)
    require "samagotchi/session"
    Samagotchi::SessionMessages::Loaded.new(messages: messages, generation: nil, lines: nil)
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
    kept = yield(saved_messages(id, state_dir: state_dir))
    if data.key?(Samagotchi::SessionMessages::LOG_KEY)
      # A split file: the messages into a new generation <id>.json names.
      content = kept.map { |message| "#{JSON.generate(message)}\n" }.join
      name = "messages-#{SecureRandom.hex(4)}.jsonl"
      File.binwrite(File.join(Samagotchi::Session.session_dir(id, state_dir: state_dir), name), content)
      data[Samagotchi::SessionMessages::LOG_KEY] = { "v" => 1, "file" => name, "count" => kept.size, "bytes" => content.bytesize }
    else
      data[Samagotchi::SessionMessages::KEY] = kept
    end
    File.write(path, "#{JSON.pretty_generate(data)}\n")
  end

  # Break a saved session the way a crash can: <id>.json names a messages
  # file that isn't there. A listing gives it as a broken row (#damaged), a
  # full load raises Session::Corrupted.
  # @param state_dir [String, nil] the sessions folder (nil: the default one)
  def damage_saved_messages(id, state_dir: nil)
    require "samagotchi/session"
    state_dir ||= Samagotchi::Session.default_state_dir
    path = Samagotchi::Session.session_file(id, state_dir: state_dir)
    data = JSON.parse(File.read(path)).except(Samagotchi::SessionMessages::KEY)
    data[Samagotchi::SessionMessages::LOG_KEY] = { "v" => 1, "file" => "messages-00000000.jsonl", "count" => 1, "bytes" => 10 }
    File.write(path, "#{JSON.pretty_generate(data)}\n")
  end
end
