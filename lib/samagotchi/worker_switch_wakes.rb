# frozen_string_literal: true

require "securerandom"
require "time"

require_relative "child_reports"
require_relative "client_id"
require_relative "context_note"
require_relative "log"
require_relative "task_watch"
require_relative "turn_origin"
require_relative "plugin/reload_words"

module Samagotchi
  # A worker's plugin switch wake (plan D): the results of the agent's
  # approved switches, which the worker ran at a turn's end
  # (Worker::PluginSwitchesPart), wait here in memory as pending results.
  # #take, in the idle pass, writes them as the note that starts a wake turn
  # (session.task_wakes: wake, the gate open: WorkerWakes#task_open?, nothing
  # queued); #absorb gives them to a prompt's turn as a plain note (one typed
  # first, the gate shut, or session.task_wakes queue or off: a switch
  # changed the code the session runs, so it is told even with off). A
  # result kept only for a plain note (a canceled turn's) never wakes. On the
  # loop's thread, as WorkerTaskWakes; lost if the worker leaves first.
  class WorkerSwitchWakes
    # What the wake turn's note ends with (as TaskFinishNote::WAKE_TEXT).
    WAKE_TEXT = "chi started this turn because the plugin switch you asked for was done; your user didn't write anything"
    # What the result of a switch the agent asked for ends with, in the
    # note only (the switch's row shows the person's answer alone): the
    # answer names /reload forms, so the agent's own road is named after.
    APPROVED = "The agent asked; the user approved. #{Plugin::ReloadWords::AGENT_ROAD}".freeze

    # One pending result: its +text+ (the command's output and the ending,
    # or why it didn't run), its +bundle+, and whether it may start a wake.
    Pending = Data.define(:bundle, :text, :wake)

    # The wake turn to run (Worker#run_wake's mark): its note is in the
    # conversation as the turn's first message.
    SwitchWake = Data.define(:bundles, :turn_id, :plain_note) do
      def origin = TurnOrigin.new(client_id: ClientId.switch(bundles.first))
      def note = plain_note
    end

    # @param wakes [WorkerWakes] the wake budget (shared with every kind)
    # @param awaiting_continue [#call] whether a continue offer waits
    # @param idle [#call] nothing queued and no exit asked for
    # @param save [#call] saves the session
    def initialize(engine:, session:, event_log:, wakes:, awaiting_continue:, idle:, save:)
      @engine = engine
      @session = session
      @event_log = event_log
      @wakes = wakes
      @awaiting_continue = awaiting_continue
      @idle = idle
      @save = save
      @pending = []
    end

    # A switch's result waits for the next turn.
    def add(bundle, text, wake: true)
      @pending << Pending.new(bundle: bundle.to_s, text: text.to_s, wake: wake)
      nil
    end

    # Whether a result would start a wake turn now (next_turn_waiting).
    def due? = TaskWatch.mode == "wake" && @pending.any?(&:wake) && @wakes.task_open?(awaiting_continue: @awaiting_continue.call)

    # The pending results as the wake turn's first message, when the gate
    # is open; else nil (they wait for #absorb). A spent budget is told once.
    # @return [SwitchWake, nil]
    def take
      return nil unless @pending.any?(&:wake) && TaskWatch.mode == "wake"

      unless @idle.call && @wakes.task_open?(awaiting_continue: @awaiting_continue.call)
        budget_notice if @wakes.spent?
        return nil
      end

      taken = @pending
      turn_id = SecureRandom.uuid
      plain = note(taken)
      @engine.add_context_note(@session, wake_note(plain, turn_id))
      @pending = []
      @save.call
      SwitchWake.new(bundles: taken.map(&:bundle).uniq, turn_id: turn_id, plain_note: plain)
    end

    # Before a prompt's turn: the pending results join it as a plain note.
    def absorb
      return if @pending.empty?

      taken = @pending
      @engine.add_context_note(@session, note(taken))
      @pending = []
      @save.call
    rescue StandardError => e
      Log.warn(:worker, "switch_note_failed", error: e.class.name, msg: e.message)
    end

    private

    # One plain note for every pending result.
    def note(pending)
      { note_id: "switch-#{SecureRandom.hex(6)}", source: Plugin::ReloadWords::NOTE_SOURCE, header: ContextNote::HEADER,
        text: pending.map(&:text).join("\n\n"), created_at: Time.now.iso8601 }
    end

    # The same note as the wake turn's first message (same id: a failed wake
    # puts the plain one back in its place, WorkerInbound#unmark_wake).
    def wake_note(plain, turn_id) = plain.merge(text: "#{plain[:text]}\n#{WAKE_TEXT}", turn_start: true, turn_id: turn_id)

    def budget_notice
      return unless @wakes.notice_budget!

      @event_log.announce(type: :hook_notice, hook: "plugins", level: :info, between_turns: true,
                          text: "a plugin switch's result is noted; the model reads it with your next message " \
                                "(#{@wakes.max} wake turn#{"s" if @wakes.max != 1} in a row, #{ChildRing::MAX_WAKES_KEY})")
    end
  end
end
