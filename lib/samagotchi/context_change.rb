# frozen_string_literal: true

require_relative "session"
require_relative "session_transition"
require_relative "context_sources"
require_relative "session_chain/sharing"

module Samagotchi
  # A change to a session's own context sources (an add, a remove) under a
  # shared hold of the session's transition lock (SessionChain::Sharing),
  # so a continue (ContextSources.move) can't copy them in between. Its
  # callers: SessionAccess::Local (chi context add / rm) and chi web's URL
  # add and detach. Outside ContextSources, which knows nothing of the lock.
  module ContextChange
    module_function

    # The block under the hold. A session whose file is gone takes no hold
    # (its folder is not made again).
    # @param state_dir [String] the sessions dir
    # @raise [ContextSources::Held] a transition holds it now (nothing
    #   written): Busy's words, or, for a continue (or an older chi's holder
    #   that names no kind) with a new link, that link named
    def under(session_id, state_dir:)
      return yield unless Session.exist?(session_id, state_dir: state_dir)

      SessionChain::Sharing.under(session_id, state_dir: state_dir) do |sharing|
        next yield if sharing.nil?

        raise ContextSources::Held, refusal(sharing)
      end
    end

    # The words for a held lock, as the inbox names its link: a delete, a
    # stop or an archive names nobody (Busy's words); a continue's new link
    # in flight "try again in a moment", a saved one "change it there".
    def refusal(sharing)
      if sharing.is_a?(SessionChain::Sharing::Held) || SessionTransition.other_than_continue?(sharing.kind)
        return sharing.busy.message
      end

      "#{sharing.refusal.message}#{sharing.in_flight? ? "; try again in a moment" : ": change it there"}"
    end
  end
end
