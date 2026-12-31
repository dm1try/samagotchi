# frozen_string_literal: true

require "json"
require_relative "../degrade"
require_relative "../log"
require_relative "../session_protection"
require_relative "../state_format"

module Samagotchi
  class Schedules
    # Schedules as a SessionProtection protector: an enabled schedule holds
    # its anchor, its head and its resolved target (#target_of). A disabled
    # one holds nothing. The file is read strict (#protection_entries): one
    # that is there but doesn't read, or holds an entry that doesn't, raises
    # SessionProtection::Unreadable (the tick and the other readers keep
    # their own rules; chi schedule cancel ID drops such an entry,
    # #cancel_unreadable). A missing file holds nothing.
    #
    # Its lenient sibling, #waiting: the schedules waiting on a session
    # (the same target predicate, #targeting, over the lenient read) and
    # whether it is stopped (BusyPart.stop_holds?), the one reader of
    # "is a schedule waiting here, and why": the Stop sheet's #waiting_on,
    # #stopped_target (add, enable, schedule_task) and the page's marks
    # (MarksPart.session_marks, through #waiting_by_target) all read it. A
    # firing in flight is waiting too: the Stop sheet and the page's bar
    # both name it.
    module ProtectionPart
      # The schedules waiting on one session: +entries+ the enabled ones
      # whose resolved target it is, the earliest due first, a firing in
      # flight among them; +stopped+ every firing on it skips as stopped
      # (BusyPart.stop_holds?).
      Waiting = Data.define(:session_id, :entries, :stopped) do
        def stopped? = stopped
      end

      def self.included(base) = base.extend(ClassMethods)

      module ClassMethods
        # The stop's caller (chi web's holds route, chi sessions stop): the
        # schedules #waiting_on names, as [{id:, title:}]. It never raises: a
        # store or a chain walk that fails is no schedules and one log line,
        # and the stop goes on.
        # @param state_dir [String, nil] the sessions' directory
        # @return [Array<Hash>]
        def waiting_on(session_id, state_dir: nil)
          new(state_dir: state_dir).waiting_on(session_id).map { |entry| { id: entry.id, title: entry.title } }
        rescue StandardError => e
          Log.warn(:worker, "schedules_waiting_unreadable", sid: session_id, error: e.class.name, msg: e.message)
          []
        end

        # Whether a schedule runs against +session_id+: it is an enabled one's
        # head, or a firing's turn is pending in it (a fired `date` entry is
        # already off). One quiet read of the file, no session listing: a link
        # a person continued by hand counts from the next firing on. It never
        # raises; a file that doesn't read is false.
        # @param state_dir [String, nil] the sessions' directory
        # @return [Boolean]
        def runs_against?(session_id, state_dir: nil)
          return false if session_id.nil?

          new(state_dir: state_dir).entries(include_disabled: true, quiet: true).any? do |entry|
            (entry.enabled && entry.head == session_id) || entry.pending_session_id == session_id
          end
        rescue StandardError => e
          Log.warn(:worker, "schedules_against_unreadable", sid: session_id, error: e.class.name, msg: e.message)
          false
        end
      end

      # The enabled schedules a stop of +session_id+ leaves waiting: the ones
      # whose resolved target (#target_of: a chain's end, a hand-continued
      # link too, or a same-mode session) it is, the earliest due first. Every
      # tick skips them while it is stopped. A lenient, quiet read (a Stop
      # tap logs nothing about the store); no enabled schedule lists no
      # session.
      # @return [Array<Entry>]
      def waiting_on(session_id) = waiting(session_id).entries

      # The schedules waiting on +session_id+ and whether it is stopped
      # (Waiting), from a lenient, quiet read.
      # @return [Waiting]
      def waiting(session_id)
        Waiting.new(session_id: session_id, entries: targeting(session_id, entries(quiet: true)), stopped: stopped?(session_id))
      end

      # The session the entry would act on when it is stopped now: the same
      # resolution the tick uses (#target_of), stopped as the tick reads it
      # (#stopped?: the marker, not the saved status, BusyPart.stop_holds?).
      # nil when the entry does not resolve, the target is not stopped, or the
      # walk or the presence cannot be read: this is a line a caller prints,
      # never a check, so it never raises.
      # @return [String, nil] the id of the stopped session
      def stopped_target(entry)
        Degrade.call(:worker, "schedules_stopped_target_unreadable") do
          target = target_of(entry, links_now).first
          target && stopped?(target) ? target : nil
        end
      end

      # @return [Array<String>] the ids retention keeps
      def protected_ids
        links = links_now
        protection_entries.flat_map { |entry| [entry.anchor, entry.head, target_of(entry, links).first] }.compact.uniq
      end

      # The enabled schedule a delete of +session_id+ would break: one whose
      # anchor or head it is, else one whose target (#protecting) it is. A
      # head deleted would make the schedule fall back to its anchor (an
      # archived link) and fail.
      # @return [SessionProtection::Hold, nil] reason :scheduled
      def hold(session_id, snapshot: nil)
        list = protection_entries
        entry = list.find { |candidate| candidate.anchor == session_id || candidate.head == session_id } ||
                protecting(session_id, list, snapshot)
        entry && SessionProtection::Hold.new(session_id: session_id, reason: :scheduled, ref: entry.id)
      end

      # #hold of each of +ids+, over one strict read of the file and, only
      # when some id is no schedule's anchor or head, one session listing (a
      # Links given this file's own anchor heads; +snapshot+'s sessions when
      # given): a batch delete's check.
      # Fail-closed as #hold: a store that doesn't read raises for the whole
      # batch. No ids, no read.
      # @return [Hash{String => SessionProtection::Hold}] the held ids only
      def holds(ids, snapshot: nil)
        return {} if ids.empty?

        list = protection_entries
        by_target = nil
        ids.each_with_object({}) do |sid, held|
          entry = list.find { |candidate| candidate.anchor == sid || candidate.head == sid }
          entry ||= (by_target ||= waiting_by_target(list, links: batch_links(list, snapshot)))[sid]&.first
          held[sid] = SessionProtection::Hold.new(session_id: sid, reason: :scheduled, ref: entry.id) if entry
        end
      end

      # The first enabled schedule on the chain +session_id+ belongs to (as
      # #for_chain: its anchor or head a link of it), which a chain's delete
      # would take.
      # @return [SessionProtection::Hold, nil] reason :chain_scheduled
      def chain_hold(session_id, snapshot: nil)
        ids = chain_of(session_id, snapshot: snapshot)
        entry = protection_entries.find { |candidate| ids.include?(candidate.anchor) || ids.include?(candidate.head) }
        entry && SessionProtection::Hold.new(session_id: session_id, reason: :chain_scheduled, ref: entry.id)
      end

      # The stored fields of the record #read keeps but can't read whose id
      # is exactly +id+ (lenient read: what chi schedule cancel ID drops,
      # #cancel_unreadable), for a caller that must look before it cancels
      # (the cancel_schedule tool's chain check). nil when there is none.
      # @return [Hash, nil]
      def unreadable_record(id)
        record = read.entries.find { |entry| !entry.is_a?(Entry) && entry.raw.is_a?(Hash) && entry.raw["id"] == id }
        record&.raw
      end

      private

      def protecting(session_id, list, snapshot = nil) = targeting(session_id, list, snapshot: snapshot).first

      # Each target of +list+ → its entries (in +list+'s order), over one
      # session listing (none when +list+ is empty); an entry that doesn't
      # resolve is in none. #targeting's predicate, for every session at
      # once (MarksPart.session_marks, #holds).
      # @return [Hash{String => Array<Entry>}]
      def waiting_by_target(list, links: nil)
        return {} if list.empty?

        links ||= links_now
        list.each_with_object({}) do |entry, by_target|
          target = target_of(entry, links).first
          (by_target[target] ||= []) << entry if target
        end
      end

      # #holds' one walker: none built for an empty +list+, and given the
      # file's anchor heads (#anchor_heads, a lenient read, disabled entries
      # too, as Links would read them) so it builds no second Schedules;
      # over +snapshot+'s sessions when given.
      def batch_links(list, snapshot = nil)
        return nil if list.empty?

        SessionChain::Links.new(state_dir: @state_dir, anchor_heads: anchor_heads, sessions: snapshot&.sessions)
      end

      # The entries of +list+ whose resolved target is +session_id+, over one
      # session listing (none when +list+ is empty; +snapshot+'s when given).
      def targeting(session_id, list, snapshot: nil)
        return [] if list.empty?

        links = links_now(sessions: snapshot&.sessions)
        list.select { |entry| target_of(entry, links).first == session_id }
      end

      # The enabled entries, the earliest due first (as #entries), from a
      # strict read of its own: no log line (the caller logs the refusal
      # once), a `schedules` member that isn't a list, a file chi can't open
      # (permissions, a directory) and one entry that doesn't read are all
      # Unreadable. A missing file holds nothing.
      # @raise [SessionProtection::Unreadable]
      def protection_entries
        return [] unless File.exist?(path)

        raw = JSON.parse(File.read(path))
        if raw.is_a?(Hash) && raw.key?("schedules") && !raw["schedules"].is_a?(Array)
          raise StateFormat::InvalidDocument, "schedules must be a list"
        end

        records = FORMAT.read(raw, collection: "schedules").entries
        bad = records.find { |record| !record.readable? }
        raise unreadable_entry(bad) if bad

        records.map { |record| Entry.from_record(record) }.select(&:enabled).sort_by { |entry| [entry.next_due.to_s, entry.id] }
      rescue JSON::ParserError, StateFormat::InvalidDocument, SystemCallError => e
        raise SessionProtection::Unreadable.new(FILE, e.message)
      end

      # One entry that doesn't read: named by its id when it has one, so
      # chi schedule cancel can drop it (#cancel_unreadable).
      def unreadable_entry(record)
        id = record.raw.is_a?(Hash) ? record.raw["id"] : nil
        lacks = "lacks #{record.missing.join(", ")}"
        return SessionProtection::Unreadable.new(FILE, lacks, entry: id) if id.is_a?(String) && !id.empty?

        SessionProtection::Unreadable.new(FILE, "a schedule without an id #{lacks}")
      end

      # chi schedule cancel ID of a record #read keeps but can't read (#entries
      # and #lookup never see it): removed by its exact id, under the lock,
      # the way out of an Unreadable hold. nil when there is none.
      def cancel_unreadable(id)
        unreadable = ->(record) { !record.is_a?(Entry) && record.raw.is_a?(Hash) && record.raw["id"] == id }
        # The lenient read first: a store that isn't JSON has no such record
        # and stays as it is (no strict read, no rewrite).
        return nil unless read.entries.any?(&unreadable)

        removed = nil
        write_under_lock do |file|
          removed = file.entries.find(&unreadable)
          file.entries.delete(removed) if removed
        end
        removed
      end
    end
  end
end
