# frozen_string_literal: true

require_relative "paths"
require_relative "peer_mailbox"
require_relative "session_inbox"
require_relative "log"

module Samagotchi
  # The note a pairing leaves in its session's conversation (a start or an
  # end): one context note, non-waking, absorbed by the worker between
  # turns (SessionInbox.write_note → Engine#add_context_note), a tail
  # system message the next turn sees. Append-only: no system prompt
  # change, no tool change.
  module PeerPairNote
    # The peer bundles' product names, word'd in the note ("Claude Code");
    # another peer's label ("Echo") is what the note calls it.
    APP = { "claude" => "Claude Code", "codex" => "Codex", "vibe" => "Vibe" }.freeze

    module_function

    # Words of a pairing that started (a new pairing, or one that replaced a
    # gone one). +folder+: the peer session's folder when the caller knows it.
    # +elsewhere+: that folder is in another project than the session's.
    def pair(peer, folder: nil, elsewhere: false)
      folder = folder.to_s.strip
      if elsewhere
        return "Paired with a #{app_of(peer)} session in another project (folder #{Paths.tilde(folder)}): give full paths. " \
               "#{peer}_send reaches it; its answers arrive as notes."
      end

      "Paired with a #{app_of(peer)} session#{" (folder #{Paths.tilde(folder)})" unless folder.empty?}. " \
        "#{peer}_send reaches it; its answers arrive as notes."
    end

    # Words of a pairing that ended: +why+ is the plain reason ("unpaired",
    # "its inbox is gone").
    def ended(peer, why) = "No longer paired with #{app_of(peer)} (#{why})."

    # Writes +text+ as a context note for +session_id+'s worker (+state_dir+:
    # the state dir, nil for the default). Never raises: a note that can't
    # be written is logged and the pair goes on.
    def write(session_id, text, state_dir: nil)
      return nil unless session_id.is_a?(String) && !session_id.empty?

      SessionInbox.write_note(session_id, text: text, source: "pairing", state_dir: state_dir)
    rescue StandardError => e
      Log.warn(:peer, "pairing_note_failed", sid: session_id.to_s[0, 8], error: e.class.name, msg: e.message)
      nil
    end

    def app_of(peer) = APP.fetch(peer.to_s, PeerMailbox.label(peer))
  end
end
