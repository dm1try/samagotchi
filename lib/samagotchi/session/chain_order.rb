# frozen_string_literal: true

module Samagotchi
  class Session
    # The one key of a chain's session order: oldest created_at first, a tie
    # by id (unparsable created_at sorts as the epoch, as .sort_time does).
    # SessionChain::Links#by_created and NoteMove's adoption walk sort by it,
    # so a fork's tie gives the same successor to both. On Session, not on
    # Links: Links already reaches NoteMove (Links → Schedules →
    # SessionContinue → NoteMove), so a NoteMove → Links edge would close a
    # class cycle and grow the knot spec/architecture/class_cycle_spec.rb
    # pins. Session is the leaf both already stand on. Its own file because
    # session.rb sits at its FileSize cap (.rubocop.yml's Caps;
    # docs/testing.md: split, never raise), as worker/ and schedules/ split
    # their classes.
    # @return [Array(Time, String)]
    def self.chain_order_key(id, created_at)
      [sort_time(created_at), id.to_s]
    end
  end
end
