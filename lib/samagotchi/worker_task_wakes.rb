# frozen_string_literal: true

require "securerandom"
require "time"

require_relative "child_reports"
require_relative "degrade"
require_relative "log"
require_relative "task_finish_note"
require_relative "task_watch"
require_relative "tool_output_cut"
require_relative "task_transcript"
require_relative "worker_inbound"
require_relative "worker_wakes"
require_relative "work_mark"

module Samagotchi
  # A worker's finish wake (docs/internals/background-tasks.md, Finish
  # wake): its TaskWatch, fed by the Engine's raw events (#observe), and
  # the TASK FINISHED notes for the tasks that finished unseen. #take
  # writes them and hands back the wake turn to run, which the Worker runs
  # (Worker#run_wake); #absorb gives them to a prompt's turn as plain notes.
  # Beside the watch it keeps the session's WorkMark, which the lists read:
  # every running task, watched or not, whatever session.task_wakes says.
  # On the loop's thread, like WorkerInbound.
  class WorkerTaskWakes
    # @return [TaskWatch]
    attr_reader :watch

    # @param event_log [SessionObserver] the Engine's event log (the task notice)
    # @param wakes [WorkerWakes] the wake budget a task's wake asks
    # @param awaiting_continue [#call] whether a continue offer waits
    # @param idle [#call] nothing queued and no exit asked for: a finish
    #   may start a turn
    # @param save [#call] saves the session (a failure is the callee's to log)
    # @param session_dir [String] the session's folder (WorkMark's file)
    def initialize(engine:, event_log:, session:, wakes:, awaiting_continue:, idle:, save:, session_dir:)
      @engine = engine
      @event_log = event_log
      @session = session
      @wakes = wakes
      @awaiting_continue = awaiting_continue
      @idle = idle
      @save = save
      @watch = TaskWatch.new
      @work_mark = WorkMark.new(session_dir: session_dir, messages: -> { @engine.messages_checkpoint })
    end

    # The Engine's raw events feed the task watch (session.task_wakes not
    # off): a result that started a task or showed its end, a turn's start,
    # a user's Stop of it (M5). The work mark hears them all.
    def observe(event)
      @work_mark.observe(event)
      case event[:type]
      when :tool_call_completed then @watch.observe(event) unless TaskWatch.mode == "off"
      when :turn_started then @watch.turn_started
      when :turn_canceled then @watch.turn_canceled(event[:cancellation_reason])
      end
    end

    # Say on disk which background tasks go on (WorkMark#tick): on the loop's
    # thread, before it sleeps and as the worker leaves.
    def mark_work = @work_mark.tick

    # Watch the user's own `!` line that went on as the task +id+: its end is
    # a plain note, never a turn, and it doesn't keep the worker up.
    def watch_shell(id, limit_sec:)
      @watch.add(id, limit_sec: limit_sec, note_only: true) unless TaskWatch.mode == "off"
    end

    # As a worker starts: the session's `!` tasks still running, which an
    # older worker moved, are watched again. One that ended while no worker
    # ran gets no note. A failure is logged; the worker starts all the same.
    def watch_saved_shells
      Degrade.call(:worker, "shell_tasks_not_watched") do
        shells = Array(@session.messages).filter_map { |message| (id = TaskTranscript.shell_id(message)) && [id, message] }
        unless shells.empty? || TaskWatch.mode == "off"
          shells.each { |id, message| watch_shell(id, limit_sec: saved_limit(id, message)) if own_running_shell(id) }
        end
      end
    end

    # The user's own `!` tasks still running, for chi web's Stop
    # (Worker#stop_sheet_tasks). From the messages, not the watch: a `!` is
    # note-only there (it holds nothing up), and with session.task_wakes: off
    # nothing is watched. [] when they can't be read, logged.
    # @return [Array<TaskWatch::Running>]
    def running_shells
      Degrade.call(:worker, "shell_tasks_unreadable", fallback: []) do
        ids = @engine.messages_checkpoint.filter_map { |message| TaskTranscript.shell_id(message) }.uniq
        ids.filter_map { |id| (record = own_running_shell(id)) && TaskWatch::Running.of(id, record) }
      end
    end

    # Whether a finished task would start a wake turn now: the Engine skips
    # the turn-end warm-up then (next_turn_waiting).
    def due?
      TaskWatch.mode == "wake" && @watch.any? && @wakes.task_open?(awaiting_continue: @awaiting_continue.call) &&
        @watch.finished?
    end

    # The background tasks this session started that finished unseen
    # (TaskWatch#take_finished), each as a TASK FINISHED note
    # (TaskFinishNote): the first one not note-only starts a wake turn from
    # task:<id> when session.task_wakes is wake, nothing is queued, no exit
    # was asked for and the wake budget is open (WorkerWakes#task_open?);
    # the others, and every one otherwise, are plain notes for the next
    # turn (M2). A spent budget is announced once.
    # @return [WorkerInbound::TaskWake, nil] the wake turn to run now
    def take
      return nil if @wakes.in_grace? || !@watch.any?

      finished = take_finished
      return nil if finished.empty?

      waking = finished.find { |entry, _| !entry.note_only } if wake_open?
      task_wake = note_finished(finished, waking: waking)
      return nil if task_wake == :failed

      @save.call
      return task_wake if task_wake

      budget_notice(finished.count { |entry, _| !entry.note_only }) if TaskWatch.mode == "wake" && @wakes.spent?
      nil
    end

    # Before a prompt's turn: the finished tasks join it as plain notes.
    def absorb
      return unless @watch.any?

      finished = take_finished
      return if finished.empty?
      return if note_finished(finished) == :failed

      @save.call
    end

    private

    # The record of +id+ when it is a `!` task that runs and that this session
    # started, else nil. A fork's messages are copies, so a task older than the
    # session is its parent's, and only the parent notes its end and stops it.
    # started_at has whole seconds.
    # @return [Tools::TaskRecord, nil]
    def own_running_shell(id)
      record, = Tools::TaskRuntime.get_record(id)
      return nil unless record&.running? && record.from_shell?

      record if Time.iso8601(record.started_at.to_s).to_i >= Time.iso8601(@session.created_at.to_s).to_i
    end

    # The limit in the saved message's hand-over line, the one before the
    # task's own id: the command's text may hold such a line too.
    def saved_limit(id, message)
      line = TaskTranscript.utf8(message[:content])[/^[^\n]*(?=\ntask_id: #{Regexp.escape(id)}$)/]
      line && line[TaskWatch::HANDED_OVER_LIMIT, 1]&.to_i
    end

    # Each finished task's note into the conversation: +waking+'s as the
    # wake turn's start, the others plain. A note that can't be written (a
    # log that can't be read, say) puts it and the ones after it back in
    # the watch for the next look.
    # @return [WorkerInbound::TaskWake, nil, :failed]
    def note_finished(finished, waking: nil)
      written = []
      (finished - [waking]).each do |entry, record|
        add_note(entry, record)
        written << entry
      end
      waking && add_wake_note(*waking)
    rescue StandardError => e
      Log.warn(:worker, "task_note_failed", error: e.class.name, msg: e.message)
      @watch.put_back(finished.map(&:first) - written)
      :failed
    end

    # Only the tasks the conversation still holds (a !rollback, a restored
    # turn may have dropped the result that started one). A failure to
    # read them is logged and counted (TaskWatch#look_failed: past
    # TaskWatch::MAX_FAILURES they no longer hold the worker up): they wait
    # for the next look.
    def take_finished
      @watch.take_finished(keep: TaskTranscript.created_ids_in(@engine.messages_checkpoint))
    rescue StandardError => e
      Log.warn(:worker, "task_watch_failed", error: e.class.name, msg: e.message)
      @watch.look_failed
      []
    end

    def wake_open?
      TaskWatch.mode == "wake" && @idle.call && @wakes.task_open?(awaiting_continue: @awaiting_continue.call)
    end

    def note(entry, record, wake:, turn_id: nil)
      TaskFinishNote.note(record, limit_sec: entry.limit_sec, early_sec: entry.early_sec, wake: wake, turn_id: turn_id,
                                  cap: ToolOutputCut.max_chars(nil))
    end

    def add_note(entry, record)
      @engine.add_context_note(@session, note(entry, record, wake: false))
    end

    # The wake note, in the conversation as the wake turn's first message
    # (before TurnFlow#before_prompt_turn, so a restore keeps it).
    # @return [WorkerInbound::TaskWake]
    def add_wake_note(entry, record)
      turn_id = SecureRandom.uuid
      @engine.add_context_note(@session, note(entry, record, wake: true, turn_id: turn_id))
      WorkerInbound::TaskWake.new(id: entry.id, turn_id: turn_id, plain_note: note(entry, record, wake: false))
    end

    # The wake budget is spent: the UIs hear once that finished tasks wait
    # as notes (one notice per stretch, shared with the other kinds).
    def budget_notice(count)
      return unless count.positive? && @wakes.notice_budget!

      @event_log.announce(type: :hook_notice, hook: "task", level: :info, between_turns: true,
                          text: "#{count} finished background task#{"s" if count != 1} noted; the model reads " \
                                "#{count == 1 ? "it" : "them"} with your next message " \
                                "(#{@wakes.max} wake turn#{"s" if @wakes.max != 1} in a row, #{ChildRing::MAX_WAKES_KEY})")
    end
  end
end
