# frozen_string_literal: true

require_relative "../tool_names"

module Samagotchi
  module Tools
    # The durable schedules of this session's chain (docs/scheduling.md): each
    # line names the schedule (its title, or the start of its prompt), then its
    # mode, recurrence, next due and target. Another session's schedules are
    # out of reach unless the call says `all: true`; `chi schedule list` is the
    # machine-wide view. Disabled ones it leaves out are counted in one line
    # (ScheduleDisplay.hidden_line). Schedules is required inside the call, so the testing
    # kit does not pay for the session lifecycle at load time.
    class ListSchedules
      NAME = ToolNames::ListSchedules::NAME

      def self.name = NAME

      def self.call(_content, include_disabled: false, all: false, peers: nil)
        # Required here, not at the top of the file: the kit does not pay
        # for the session lifecycle until a schedule is actually used
        # (spec/samagotchi/testing/sandbox_spec.rb counts the chi files the
        # kit loads, and schedule_display joins the same require).
        require_relative "../schedules"
        require_relative "../schedule_display"
        wanted = include_disabled == true || include_disabled.to_s.strip.casecmp?("true")
        want_all = all == true || all.to_s.strip.casecmp?("true")
        schedules = Samagotchi::Schedules.new(state_dir: peers&.state_dir)

        scoped = !want_all && peers&.session_id
        # Read once, disabled ones too: the rows and the count agree.
        every = scoped ? schedules.for_chain(peers.session_id, include_disabled: true) : schedules.entries(include_disabled: true)
        entries = wanted ? every : every.select(&:enabled)
        hidden = ScheduleDisplay.hidden_line(every - entries, "call with include_disabled: true")

        if entries.empty?
          none = scoped ? "No schedules in this session's chain. `chi schedule list` shows every schedule on this machine." : "No schedules."
          [none, hidden].compact.join("\n")
        else
          lines = entries.map do |entry|
            flags = []
            flags << "skips #{entry.skips} of #{entry.max_skips}" if entry.skips.positive?
            flags << ScheduleDisplay.off_words(entry) unless entry.enabled
            flags << "if: #{ScheduleDisplay.condition_words(entry)}" unless entry.condition.nil?
            "#{entry.id}  #{ScheduleDisplay.name(entry)}  #{entry.target_words}  #{entry.recurrence_words}  " \
              "next #{entry.next_due}  #{flags.join(", ")}".rstrip
          end
          lines << hidden if hidden
          lines << "These are this session's chain only; `chi schedule list` shows every schedule on this machine." if scoped
          lines.join("\n")
        end
      rescue StandardError => e
        "Error: #{e.message}"
      end
    end
  end
end
