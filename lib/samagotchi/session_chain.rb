# frozen_string_literal: true

require_relative "session"
require_relative "session_chain/links"
require_relative "speaker"

module Samagotchi
  # Session chains: a session that continues an earlier one (Session#continues),
  # "the next run of the same routine". The chain is derived, never stored:
  # follow +continues+ back for the earlier links, forward (the session whose
  # +continues+ names this one) for the later ones. A link is continued at
  # most once (SessionContinue.run refuses a second), so the
  # chain's latest link is the one nobody continues. Every walk is
  # SessionChain::Links'.
  module SessionChain
    # `--continues last:<id>`: the latest link of the chain <id> is in.
    LAST_PREFIX = "last:"
    # Who the carry note is from (ContextNote's label: "note from session chain").
    NOTE_SOURCE = "session chain"

    module_function

    # The session that continues +id+, else nil. Archived ones count: an
    # archived link is still a link (Links#next_of). +snapshot+: an
    # operation's (SessionManager.snapshot), its links walked; nil lists.
    # @return [String, nil]
    def next_of(id, state_dir:, snapshot: nil) = links_of(state_dir, snapshot).next_of(id)

    # The chain's latest link from +id+ on: +id+ itself when nobody
    # continues it (Links#latest: one listing, walked forward).
    # @return [String]
    def latest(id, state_dir:, snapshot: nil) = links_of(state_dir, snapshot).latest(id)

    # +snapshot+'s links, else a Links that lists for itself.
    def links_of(state_dir, snapshot) = snapshot&.links || Links.new(state_dir: state_dir)

    # A session to continue as the CLI and the web name it: an id, a unique
    # prefix, or `last:<id or prefix>` for that chain's latest link.
    # @return [String] the full id of an existing session
    # @raise [Session::NotFound] none such (Session::AmbiguousId for a prefix of several)
    def resolve(ref, state_dir:, snapshot: nil)
      given = ref.to_s.strip
      last = given.start_with?(LAST_PREFIX)
      given = given.delete_prefix(LAST_PREFIX) if last
      id = begin
        Session.resolve!(given, state_dir: state_dir)
      rescue Session::NotFound
        raise Session::NotFound, ref # as given, last: and all
      end

      last ? latest(id, state_dir: state_dir, snapshot: snapshot) : id
    end

    # What web `continue →` prefills in +previous+'s next link: +previous+'s
    # own first typed message when +previous+ is itself a continuation (so a
    # chain's opener comes back on every link, edited once for all later
    # ones), else nil (a chain's first link's first message is its task; the
    # page falls back to its constant). Typed means a user message with text
    # and no kind: Engine#turn_messages' (turn_id), or a checkpointed prompt
    # (none); a stored `!shell` line ("!(cmd)\n<output>", no turn_id) is not.
    # @param previous [Session]
    # @return [String, nil]
    def opener_for(previous)
      return nil unless previous.continues

      previous.messages.each do |msg|
        next unless msg[:role] == "user" && msg[:kind].nil?

        text = msg[:content]
        next unless text.is_a?(String) && !text.strip.empty?
        next if Speaker.shell_line?(msg)

        return text.strip
      end
      nil
    end
  end
end
