# frozen_string_literal: true

require_relative "../log"
require_relative "../prompt_history"
require_relative "away/own_line"
require_relative "away/rows"
require_relative "away/store"

module Samagotchi
  module Web
    # "While you were away": when the owner was last here, and the one list
    # every device shows when they come back (docs/internals/web-push.md,
    # While you were away; the answer's fields are there too). Decided here,
    # never by a page.
    #
    # Here is the later of the last touch on a chi page and the last prompt
    # typed at any chi prompt. Back is a page looked at AFTER later. A look
    # only shows a list; the first touch fixes it (Store): from then on rows
    # only leave. A finished row leaves when the owner opens its session or
    # writes there, one that needs them when it no longer waits; with
    # neither kind left (Rows::COUNTED), or on Close, the list is over. A
    # new break makes a new list; only finished rows never opened come along.
    #
    # Everything runs under the Store's lock, reads the hub's projection and
    # asks no worker. A failure is logged. A report then answers no list and
    # a send goes on: neither depends on it. An open or a Close raises
    # Failed, so the page can say it again.
    class Away
      # An open or a Close that isn't kept (the file was busy, or can't be
      # written).
      class Failed < StandardError; end

      # Seconds without a touch that make a break; a shorter one is only
      # counted in the log, from SHORT on.
      AFTER = 45 * 60
      SHORT = 20 * 60
      # The last session alone is worth a list after this long.
      ALONE_AFTER = 3 * 60 * 60
      # A touch that changes nothing else is written this often.
      WRITE_EVERY = 30
      # Two reports of one touch differ by their time on the way.
      SAME_TOUCH = 1.0
      # A touched_ms over this is no touch.
      TOUCHED_MAX_MS = 366 * 24 * 60 * 60 * 1000

      # Times as the file has them (milliseconds), so one read back equals
      # the one written.
      def self.ms(time) = Time.at(time.to_i, time.nsec / 1_000_000, :millisecond)

      # @param hub [SessionHub, nil] nil: no list, nothing kept
      # @param clock [#call] the Time now (specs move it)
      # @param prompted [#call] when a prompt was last typed at a chi prompt
      #   (Time or nil): one stat
      def initialize(hub:, state_dir:, clock: -> { Time.now }, prompted: -> { PromptHistory.signature&.first })
        @hub = hub
        @store = Store.new(state_dir: state_dir)
        @lines = OwnLine.new(state_dir: state_dir)
        @clock = clock
        @prompted = prompted
        # [the file's here, the later touch not written yet], under the lock.
        @unwritten = nil
      end

      # A page's presence report (PushRoutes; string keys): +look+ whether
      # the page is visible and focused, +touched_ms+ how long ago it was
      # last touched (null: never), +session+ and +draft+ the session on
      # view and whether it has unsent text. A page of an older chi sends
      # none of them: in front counts as a touch now, which makes no list
      # (that page can't show it, so it would wait unseen for the next one).
      # @return [Hash, nil] the list now
      def report(body)
        visit(look: body["look"] == true) do |now|
          at = touched_at(body, now.time)
          next unless at

          now.touch(at, session: known?(body["session"]) ? body["session"] : nil, draft: body["draft"] == true, shows: body.key?("touched_ms"))
        end
      rescue Failed
        nil
      end

      # The owner opened +id+, or wrote there. +touch+ false: the page did
      # it for them (a Continue).
      # @return [Hash, nil] the list now
      # @raise [Failed] not kept
      def open(id, touch: true)
        visit do |now|
          now.touch(now.time, session: id) if touch
          now.open(id)
        end
      end

      # The owner closed the list, on every device.
      # @return [nil]
      # @raise [Failed] not kept
      def close
        visit do |now|
          now.touch(now.time)
          now.close
        end
      end

      # The owner did something on a chi page that says so by itself: a line
      # sent, before it joins the prompt history (whose time would end the
      # break before its list was made).
      def touch
        visit { |now| now.touch(now.time) }
        nil
      rescue Failed
        nil
      end

      # Whether the hub has +id+, a session made a moment ago too.
      def known?(id)
        return false unless @hub && id.is_a?(String) && id.valid_encoding? && Session.valid_id?(id)

        @hub.touch(id) unless @hub.summary(id)
        !@hub.summary(id).nil?
      end

      private

      def visit(look: false)
        return nil unless @hub

        list = nil
        @store.update do |note|
          now = Visit.new(note, time: Away.ms(@clock.call), unwritten: unwritten(note), prompted: @prompted.call, hub: @hub, lines: @lines)
          now.refresh
          yield now
          list = now.answer(look: look)
          keep(note, now.note)
        end
        list
      rescue StandardError => e
        Log.warn(:web, "away_failed", error: e.class.name)
        raise Failed
      end

      def touched_at(body, time)
        return body["front"] == true ? time : nil unless body.key?("touched_ms")

        ago = body["touched_ms"]
        time - Rational(ago.round, 1000) if ago.is_a?(Numeric) && ago.between?(0, TOUCHED_MAX_MS)
      end

      # The touch this process saw after the one in the file: only while the
      # file is still the one it saw.
      def unwritten(note) = note && @unwritten&.first == note.here ? @unwritten.last : nil

      # What goes in the file: the note as it was while only the time moved,
      # and by less than WRITE_EVERY.
      def keep(before, after)
        small = before && after.with(here: before.here) == before && (0...WRITE_EVERY).cover?(after.here - before.here)
        @unwritten = small ? [before.here, after.here] : nil
        small ? before : after
      end

      # One request's read of the note, and what it makes of it.
      class Visit
        attr_reader :time

        def initialize(note, time:, unwritten:, prompted:, hub:, lines:)
          @time = time
          @touched = [unwritten || note.here, time].min if note
          @prompted = [Away.ms(prompted), time].min if prompted
          @session = note&.session
          @draft = note ? note.draft : false
          @list = note&.list
          @hub = hub
          @lines = lines
        end

        # @return [Store::Note, nil] nil: never touched yet
        def note = @touched && Store::Note.new(here: @touched, session: @session, draft: @draft, list: @list)

        # The kept list against the sessions as they are: continued ones by
        # their newest link, gone ones out, those that no longer wait out,
        # and those the owner wrote in since.
        def refresh
          return unless @list

          had = counted
          rows = @list.rows.filter_map { |id, group| (head = index.head(id)) && [head, group] }.uniq(&:first)
          rows = rows.select { |id, group| Rows.still?(group, index.summary(id)) }
          @list = @list.with(rows: rows)
          written = written_in(rows.map(&:first))
          written.each { |id| opened(id) }
          finish("seen") if rows.empty? || (counted.zero? && (had.positive? || written.any?))
        end

        # A touch at +at+: ignored when a newer one is known, else it is the
        # last one, in +session+ (nil: none said, the one before stays;
        # +draft+ nil: kept for the same session). The first after a break
        # fixes the list, but for a page that +shows+ none.
        def touch(at, session: nil, draft: nil, shows: true)
          return if @touched && at < @touched - SAME_TOUCH

          if @touched.nil? || at > @touched
            back(at) if @touched && shows
            @touched = at
          end
          return unless session

          @draft = draft.nil? ? (@draft && session == @session) : draft
          @session = session
        end

        def open(id)
          return unless @list

          opened(index.head(id) || id)
          finish("seen") if counted.zero?
        end

        def close
          finish("closed") if @list
        end

        # The list as the page gets it: the kept one, or for a page looked
        # at after a break (+look+) the one its first touch would fix.
        # @return [Hash, nil]
        def answer(look:)
          away = look && @touched && @time - here >= AFTER
          list = away ? made(@time) : @list
          list && shown(list, fixed: !away)
        end

        private

        def here = [@touched, @prompted].compact.max

        def back(at)
          gap = at - here
          if gap >= AFTER
            before = @list
            @list = made(at)
            log_shown(gap, before) if @list
          elsif gap >= SHORT
            built = Rows.build(index, since: here, last: nil)
            Log.info(:web, "away_short", away_s: gap.round, finished: built ? built.rows.count { |_, of| of == "finished" } + built.more : 0)
          end
        end

        # The list for a break that ends at +at+ (nil: nothing calls for
        # one), from the files as they are now.
        def made(at)
          @hub.scan(tick: false)
          @index = nil
          built = Rows.build(index, since: here, last: @session, kept: finished_ids(@list), alone: @draft || at - here >= ALONE_AFTER)
          built && Store::List.new(since: here, shown_at: at, session: @session, draft: @draft, opened: [], more: built.more,
                                   rows: built.rows)
        end

        def finished_ids(list) = list ? list.rows.filter_map { |id, group| id if group == "finished" } : []

        # Every row of an opened session leaves, but one that still waits.
        def opened(id)
          @list = @list.with(opened: @list.opened | [id], rows: @list.rows.reject { |row, group| row == id && group != "need" })
        end

        # The rows' sessions with a line of the owner's since the list was
        # fixed. No session is read before a prompt was typed somewhere.
        def written_in(ids)
          since = @list.shown_at
          return [] unless @prompted && @prompted > since

          (ids - @list.opened).select do |id|
            at = @lines.of(id)&.at if Session.sort_time(index.summary(id)[:updated_at]) > since
            at && at > since
          end
        end

        def finish(how)
          Log.info(:web, "away_ended", how: how, after_s: age(@list.shown_at), opened: @list.opened.size,
                                       left_need: count(@list, "need"), left_finished: finished_in(@list))
          @list = nil
        end

        def log_shown(gap, before)
          kept = finished_ids(before).filter_map { |id| index.head(id) }
          Log.info(:web, "away_shown", away_s: gap.round, need: count(@list, "need"), middle: count(@list, "middle"),
                                       finished: finished_in(@list), running: count(@list, "running"),
                                       joined: (finished_ids(@list) & kept).size)
        end

        def count(list, group) = list.rows.count { |_, of| of == group }
        def finished_in(list) = count(list, "finished") + list.more
        def counted = @list.rows.count { |_, group| Rows.counted?(group) }

        def shown(list, fixed:)
          last = index.head(list.session)
          rows = list.rows.map do |id, group|
            Rows.show(index, id, group, now: @time).merge(draft: list.draft && id == last, wrote: group == "middle" ? wrote(id) : nil)
          end
          { since_s: age(list.since), fixed: fixed, opened: list.opened.size,
            counts: { need: count(list, "need"), finished: finished_in(list) }, more: list.more, rows: rows }
        end

        def wrote(id)
          line = @lines.of(id)
          line && { text: line.text, age_s: line.at && age(line.at) }
        end

        def age(time) = [(@time - time).round, 0].max

        # A hub that hasn't read the files yet (chi web just started) reads
        # them first: no row is taken for a deleted session.
        def index
          @index ||= begin
            @hub.scan(tick: false) unless @hub.scanned?
            Rows::Index.new(@hub.entries)
          end
        end
      end
      private_constant :Visit
    end
  end
end
