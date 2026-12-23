# frozen_string_literal: true

require "samagotchi/session_messages"

# Labelled messages covering every row of Speaker.of's table (docs in
# lib/samagotchi/speaker.rb), some as a session file has them (reloaded): what
# spec/steer_characterization_spec.rb and spec/speaker_spec.rb read. Order
# matters to the author_at golden (one mixed list).
module SpeakerFixtures
  # A message as a load gives it: its keys went to strings and back.
  reloaded = ->(message) { message.is_a?(Hash) ? Samagotchi::SessionMessages.symbolize(message) : message }
  MESSAGES = {
    "owner prompt" => { role: "user", turn_id: "t-1", content: "fix the build" },
    "owner prompt (reloaded)" => { "role" => "user", "turn_id" => "t-2", "content" => "fix the build" },
    "owner prompt, author owner" => { role: "user", turn_id: "t-3", author: "owner", content: "mine" },
    "owner prompt, reply line" => { role: "user", turn_id: "t-4", reply_line: "Reply for this message: web",
                                    content: "[Steer from x] hi" },
    "participant prompt" => { role: "user", turn_id: "t-5", author: "p:p_1", author_name: "Ann",
                              participant_mode: "pair", content: "[Steer from the user, mid-task.] do it" },
    "participant prompt, no name (reloaded)" => { "role" => "user", "turn_id" => "t-6", "author" => "p:p_2",
                                                  "content" => "review this" },
    "participant input" => { role: "user", kind: "input", author: "p:p_1", author_name: "Ann", content: "and this" },
    "participant steer" => { role: "user", kind: "steer", source: "participant", author: "p:p_1", content: "nudge" },
    "participant source, no author" => { role: "user", kind: "input", source: "participant", content: "hello" },
    "participant client source" => { "role" => "user", "source" => "participant:p_3", "content" => "hey" },
    "recovery" => { role: "user", kind: "recovery", content: "finish the tool call" },
    "shell line" => { role: "user", content: "!(env)\nZEPPELIN_HOME=/opt/zeppelin" },
    "shell-looking prompt with a turn id" => { role: "user", turn_id: "t-7", content: "!(not a shell line) the prompt" },
    "continue reason line" => { role: "user", opening_id: "o-1", content: "I chose not to continue because: x" },
    "mid-turn input typed as !(" => { role: "user", kind: "input", content: "!(ls) look" },
    "steer, no source" => { role: "user", kind: "steer", content: "go on" },
    "steer, empty source" => { role: "user", kind: "steer", source: "", content: "go on" },
    "steer, user source (reloaded)" => { "role" => "user", "kind" => "steer", "source" => "user", "content" => "go" },
    "steer, parent agent" => { role: "user", kind: "steer", source: "parent_agent", content: "do x" },
    "steer, chi send" => { "role" => "user", "kind" => "steer", "source" => "chi_send", "content" => "do y" },
    "steer, agent" => { role: "user", kind: "steer", source: "agent:Bot-1", content: "agent says" },
    "steer, session" => { role: "user", kind: "steer", source: "session:abcd1234", content: "asks" },
    "steer, automatic" => { role: "user", kind: "steer", source: "automatic:cron-x", content: "tick" },
    "steer, plugin" => { role: "user", kind: "steer", source: "check-in", content: "check in" },
    "steer, plugin_send" => { role: "user", kind: "steer", source: "plugin_send", content: "sent" },
    "input, no source" => { role: "user", kind: "input", content: "and the token?" },
    "input, empty source" => { "role" => "user", "kind" => "input", "source" => "", "content" => "and?" },
    "input, turn start" => { role: "user", kind: "input", turn_start: true, turn_id: "t-8", content: "wake" },
    "input, plugin_send" => { role: "user", kind: "input", source: "plugin_send", content: "from a plugin" },
    "input, delegate report" => { role: "user", kind: "input", source: "delegate_report", turn_start: true,
                                  turn_id: "t-9", content: "child done" },
    "input, chi send" => { role: "user", kind: "input", source: "chi_send", content: "sent" },
    "input, agent (reloaded)" => { "role" => "user", "kind" => "input", "source" => "agent:bot", "content" => "a" },
    "input, automatic" => { role: "user", kind: "input", source: "automatic:x", content: "auto" },
    "input, unknown source" => { role: "user", kind: "input", source: "mystery", content: "?" },
    "opener, agent" => { role: "user", turn_id: "t-10", source: "agent:bot", content: "please" },
    "opener, session (reloaded)" => { "role" => "user", "turn_id" => "t-11", "source" => "session:12345678",
                                      "content" => "q" },
    "opener, plugin_send" => { role: "user", turn_id: "t-12", source: "plugin_send", content: "p" },
    "user note" => { role: "user", kind: "note", content: "a note" },
    "user reminder" => { "role" => "user", "kind" => "reminder", "content" => "remember" },
    "objectives note" => { role: "user", kind: "note", objectives: ["x"], content: "[OBJECTIVES] x" },
    "system note" => { role: "system", kind: "note", content: "CONTEXT NOTE" },
    "system turn start" => { "role" => "system", "turn_start" => true, "turn_id" => "t-13", "content" => "wake note" },
    "model answer" => { role: "model", content: "done" },
    "assistant answer (reloaded)" => { "role" => "assistant", "content" => "done" },
    "tool response" => { role: "tool_response", tool_call_id: "c1", content: "ok" },
    "tool (reloaded)" => { "role" => "tool", "content" => "ok" },
    "unknown role" => { role: "narrator", content: "?" },
    "no role" => { content: "?" },
    "not a hash" => "just text"
  }.transform_values(&reloaded).freeze

  # A mixed history for author_at: an owner's turn, a participant's turn
  # (with its model, tool and note lines), a participant's line merged into
  # the owner's next turn.
  TURNS = ["owner prompt", "model answer", "participant prompt", "model answer", "tool response", "system note",
           "owner prompt (reloaded)", "participant input", "assistant answer (reloaded)", "system turn start",
           "model answer"].freeze

  AUTHORS = [nil, "", "owner", "p:x", :owner, "x"].freeze
end
