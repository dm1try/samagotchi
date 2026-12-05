# frozen_string_literal: true

require "json"

# The compatibility corpus's compat-split session (ReleaseTools.write_compat_corpus!):
# a session whose messages are in their own file beside it
# (session.split_messages: <id>/messages-<gen>.jsonl, which the session
# file's messages_log names), so the next chi's readers_spec reads what this
# one wrote split. Saved inline, then converted (SessionMessages.split_file!,
# as `chi sessions migrate` does), whatever the recording machine's setting.
module CompatSplit
  ID = "compat-split"
  STAMP = "2026-01-01T00:00:00Z"
  # Pinned, as the corpus's other ids are.
  GENERATION = "messages-c0ffee00.jsonl"

  module_function

  # Writes the session into +sessions_dir+ as +version+ wrote it.
  # @return [Array<String>] its file and its messages' file
  def write!(sessions_dir, version, at)
    require_relative "../../lib/samagotchi/session"
    messages = [{ role: "user", content: "compatibility corpus" }, { role: "model", content: "compatibility answer" }]
    Samagotchi::Session.new(id: ID, mode: "assist", model_name: "compat:model", working_directory: "/compat-fixture",
                            created_at: STAMP, updated_at: STAMP, messages: messages)
                       .save(state_dir: sessions_dir, now: at)
    path = Samagotchi::Session.session_file(ID, state_dir: sessions_dir)
    data = JSON.parse(File.read(path))
    data["written_by"] = version
    data["updated_at"] = STAMP
    File.write(path, "#{JSON.pretty_generate(data)}\n")
    Samagotchi::SessionMessages.split_file!(path, name: GENERATION)
    [path, File.join(Samagotchi::Session.session_dir(ID, state_dir: sessions_dir), GENERATION)]
  end
end
