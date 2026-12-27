# frozen_string_literal: true

require_relative "../pages"

module Samagotchi
  module Pages
    # What a page script reads of chi itself: `runtime` in a script
    # (Runner::Collector#dsl), one per run (docs/pages.md, "Reading chi's
    # data"). Each method reads in this process, from this chi's code: no
    # `chi` on PATH, no second boot, read-only. Each requires what it reads
    # only when called, so a page that never calls it stays as light as the
    # runner (spec/pages_runtime_spec.rb loads one to check).
    #
    #   runtime.schedules            every durable schedule (ScheduleList)
    #   runtime.sessions(project:, days:) a project's sessions (or every
    #                                project's) over the last days, as counts
    #                                (SessionStats::Listing)
    #   runtime.turn_excerpts(turns) the failing calls of given turns
    #                                (TurnExcerpts::Result)
    #   runtime.follow_ups(project:, days:) the end of each answer and the
    #                                start of your next message
    #                                (FollowUps::Result)
    #   runtime.guard_blocks(project:, days:) the calls a guard blocked and
    #                                what the model did next
    #                                (GuardBlocks::Result)
    #   runtime.turns(project:, days:) { |session| … } your turns and their
    #                                tool calls, one session at a time
    #                                (SavedTurns::Session, SavedTurns::Result)
    #   runtime.launch_dir           the folder `chi page run` was typed in
    #   runtime.settings             a bundle page's own config.yml settings
    #   runtime.data_dir             a bundle page's own plugin data folder
    #
    # A method comes with its first page (docs/internals/pages.md) and its
    # entries in BundleCommand::PageCalls::MEMBERS. All are stable for
    # bundles, with the members of what they return, but turn_excerpts,
    # follow_ups and guard_blocks, which are experimental.
    class Runtime
      # What a runtime read can't give: the run fails with its message.
      class Unreadable < Error; end

      # One row of a schedule's history (Schedules::HistoryPart): when, what
      # (fired, skipped, failed, missed, enabled, disabled, edited), why (the
      # words, +detail+, and as a code, +code+, nil where none is known: an
      # older row's), and the session it acted on. Times are ISO 8601 UTC strings.
      Run = Data.define(:at, :status, :detail, :session_id, :code) do
        def initialize(at:, status:, detail:, session_id:, code: nil) = super
      end

      # The members a Schedule has: the keys of `chi schedule list --format
      # json` (ScheduleDisplay.json) a page may rely on. The others (a
      # firing's token, its pending turn, extra keys) are chi's bookkeeping.
      SCHEDULE_MEMBERS = %i[id name title mode prompt recurrence_words next_due last_fired last_result enabled state
                            off_reason skips max_skips failures max_failures skip_window anchor head created_at
                            history condition].freeze

      # One schedule as `chi schedule list --format json` says it: +name+ is
      # its title or the start of its prompt in quotes, +state+ "on",
      # "firing" or "off", +off_reason+ why it is off (ScheduleDisplay.off_reason:
      # "owner", "skips", "failures", "done", "missed", "off"; nil when it
      # isn't), +history+ its Runs, oldest first, +condition+ the owner's
      # `--if CMD` ({"cmd", "by", "set_at"}; nil for none). Times are ISO
      # 8601 UTC strings, nil when there is none.
      Schedule = Data.define(*SCHEDULE_MEMBERS) do
        # @param json [Hash{String => Object}] ScheduleDisplay.json's; a
        #   missing key reads as nil (history as none), an unknown one is
        #   dropped
        def self.from_json(json)
          fields = SCHEDULE_MEMBERS.to_h { |member| [member, json[member.to_s]] }
          fields[:history] = Array(json["history"]).filter_map do |row|
            row = row.transform_keys(&:to_s) if row.is_a?(Hash)
            next nil unless row.is_a?(Hash)

            Run.new(at: row["at"], status: row["status"], detail: row["detail"], session_id: row["session_id"], code: row["code"])
          end
          new(**fields)
        end

        # The schedule as a table row (ui.table): every member but history,
        # string keys.
        def row = to_h.except(:history).transform_keys(&:to_s)
      end

      # Every schedule (+entries+, Schedules, the earliest due first),
      # Schedules#tick_warning's text when nothing ticks (+warning+, else
      # nil), and the id of each entry schedules.json holds that doesn't read
      # (+unreadable_ids+, nil for one with no id).
      ScheduleList = Data.define(:entries, :warning, :unreadable_ids) do
        include Enumerable

        def each(&) = entries.each(&)

        # Every schedule as a table row: `ui.table runtime.schedules.rows, columns: …`.
        def rows = entries.map(&:row)
      end

      # @param page [String, nil] the page this run is of (Runner's), for #settings
      # @yield the page has got text of your sessions (Runner leaves the words
      #   of a later error out of the saved failure)
      def initialize(page: nil, &on_text)
        @page = page
        @on_text = on_text || -> {}
      end

      # @return [ScheduleList]
      # @raise [Unreadable] schedules.json isn't readable JSON (Schedules::Corrupt's words)
      def schedules
        require_relative "../schedules"
        require_relative "../schedule_display"
        listing = Schedules.new.listing
        ScheduleList.new(entries: listing.entries.map { |entry| Schedule.from_json(ScheduleDisplay.json(entry)) },
                         warning: listing.warning, unreadable_ids: listing.unreadable_ids)
      rescue Schedules::Corrupt => e
        raise Unreadable, e.message
      end

      # A project's sessions over the last days, as counts:
      # SessionStats.read's value as it is. Read-only, local files only.
      # @param project [String, :all, nil] a folder (its project is read);
      #   :all, every project; nil, or a folder in no project: the newest
      #   session you started's project
      # @param days [Integer] 1 to 366; the retention may give fewer
      #   (Listing#days)
      # @return [SessionStats::Listing]
      def sessions(project: nil, days: 14)
        require_relative "../session_stats"
        SessionStats.read(project: project, days: days)
      end

      # The failing tool calls of the given turns (worst first), redacted
      # and cut, about 4k tokens in all: TurnExcerpts.read's value as it is.
      # Text from your sessions.
      # @param turns [Array<Array(String, String)>] [session_id, turn_id] pairs
      # @param include_text [Boolean] true adds each turn's prompt and answer
      # @return [TurnExcerpts::Result]
      def turn_excerpts(turns, include_text: false)
        require_relative "../turn_excerpts"
        TurnExcerpts.read(turns, include_text: include_text == true).tap { @on_text.call }
      end

      # What you wrote after each answer over the last days: the answer's
      # end and your message's start, redacted and cut: FollowUps.read's
      # value as it is. Text from your sessions.
      # @param project [String, :all, nil] as #sessions takes it
      # @param days [Integer] 1 to 366 whole days, and today; the retention
      #   may give fewer (Result#days)
      # @return [FollowUps::Result]
      def follow_ups(project: nil, days: 7)
        require_relative "../follow_ups"
        FollowUps.read(project: project, days: days).tap { @on_text.call }
      end

      # The calls a guard (a rule or a hook) blocked over the last days, with
      # facts about each and what the model did next: GuardBlocks.read's
      # value as it is.
      # @param project [String, :all, nil] as #sessions takes it
      # @param days [Integer] 1 to 366; the retention may give fewer
      #   (Result#days)
      # @param include_text [Boolean] true adds each block's reason, its call
      #   and the next one, redacted and cut: text from your sessions
      # @return [GuardBlocks::Result]
      def guard_blocks(project: nil, days: 14, include_text: false)
        require_relative "../guard_blocks"
        GuardBlocks.read(project: project, days: days, include_text: include_text == true).tap { @on_text.call if include_text == true }
      end

      # Your turns and their tool calls over the last days, one session at a
      # time: SavedTurns.read's sessions and value as they are.
      # @param project [String, :all, nil] as #sessions takes it
      # @param days [Integer] 1 to 366 whole days, and today; the retention
      #   may give fewer (Result#days)
      # @param include_text [Boolean] true adds the texts, whole, redacted
      #   when they are read: text from your sessions
      # @yieldparam session [SavedTurns::Session] the oldest first
      # @return [SavedTurns::Result]
      def turns(project: nil, days: 14, include_text: false)
        require_relative "../saved_turns"
        raise ArgumentError, SavedTurns::NO_BLOCK unless block_given?

        SavedTurns.read(project: project, days: days, include_text: include_text == true) do |session|
          @on_text.call if include_text == true
          yield session
        end
      end

      # The folder `chi page run` was typed in (absolute), nil when chi
      # web's Refresh ran the page.
      # @return [String, nil]
      def launch_dir
        dir = ENV.fetch(LAUNCH_DIR_KEY, nil)
        dir.nil? || dir.empty? ? nil : dir
      end

      # A bundle page's own settings: config.yml `bundles: <bundle>:`, only
      # the keys its manifest lists in settings:, as written (the page checks
      # their types). {} for a user's page (no config is loaded then), for a
      # bundle with no settings: and when config.yml has none.
      # @return [Hash{String => Object}] frozen
      def settings
        bundled = @page && Pages.bundled(@page)
        return {}.freeze unless bundled

        require_relative "../config"
        require_relative "../installed_bundles"
        keys = InstalledBundles.standing(bundled.bundle)&.record&.manifest&.settings
        return {}.freeze if keys.nil? || keys.empty?

        values = ConfigFile.bundle_settings[bundled.bundle] || {}
        values.transform_keys(&:to_s).slice(*keys).freeze
      end

      # A bundle page's own plugin data folder, the one its bundle's plugin
      # writes as ctx.data_dir (Paths.plugin_data_dir: the same rule):
      # absolute, not realpath'd, and never created here, so it may not
      # exist yet (the page says so). nil for a user's page and with no
      # page: nil means only "not a bundle's page".
      # @return [String, nil]
      def data_dir
        bundled = @page && Pages.bundled(@page)
        bundled ? Paths.plugin_data_dir(bundled.bundle) : nil
      end
    end
  end
end
