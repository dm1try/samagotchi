# frozen_string_literal: true

require_relative "../degrade"
require_relative "../work_mark"

module Samagotchi
  module Web
    # The background tasks that go on in sessions with no worker, as the
    # session hub knows them: which ones to look at (WorkMark's ids of a
    # worker that is gone) and what the last look found. No file changes
    # when such a task ends, so somebody has to look, and a look asks ps:
    # the hub does it on its own thread with its lock free (Watch#look),
    # never where a page waits (#reading only says what is known). A session
    # whose tasks all ended is not looked at again.
    #
    # Not thread-safe by itself: the hub calls every method here, but
    # Watch#look, under its Monitor.
    class LeftTasks
      # One session's tasks and the last look's answer.
      # ids, root: what a look asks about (WorkMark.jobs);
      # count: how many go on, nil for none or not looked yet;
      # looked: whether a look answered; ended: none of them can run any more.
      Watch = Data.define(:ids, :root, :count, :looked, :ended) do
        def initialize(ids:, root:, count: nil, looked: false, ended: false) = super

        # Ask now: a record and a ps per task that may still run.
        # @return [Watch] with the answer
        def look
          Degrade.call(:web, "left_tasks_unreadable", fallback: with(looked: true)) do
            jobs = WorkMark.jobs(ids, root: root)
            with(count: WorkMark.count(jobs), looked: true, ended: jobs.empty?)
          end
        end
      end

      def initialize
        @watches = {}
      end

      # Builds a summary of the session +id+ (the block, given the
      # left_tasks: SessionRow.build takes) and notes what to look at: a
      # session it asks about is watched, any other isn't any more.
      # @param root [String] the session's folder
      # @param shown [Integer, nil] the number shown until the first look
      # @return the block's value
      def reading(id, root:, shown:)
        asked = nil
        built = yield(lambda do |ids|
          known = @watches[id]
          asked = known && known.ids == ids && known.root == root ? known : Watch.new(ids: ids, root: root, count: shown)
          asked.count
        end)
        asked ? @watches[id] = asked : @watches.delete(id)
        built
      end

      def forget(id) = @watches.delete(id)

      # The sessions to look at now: those not looked at yet, and with +all+
      # every one whose tasks haven't all ended.
      # @return [Hash{String => Watch}]
      def due(all:) = @watches.select { |_, watch| !watch.ended && (all || !watch.looked) }

      # Take the +answer+ of a look at +watch+, unless the session changed
      # meanwhile (a worker took it, other tasks).
      # @return [Boolean] whether it was taken
      def answered(id, watch, answer)
        return false unless @watches[id].equal?(watch)

        @watches[id] = answer
        true
      end
    end
  end
end
