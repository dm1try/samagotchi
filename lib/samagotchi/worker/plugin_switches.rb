# frozen_string_literal: true

require_relative "../client_id"
require_relative "../installed_bundles"
require_relative "../log"
require_relative "../queued_command"
require_relative "../worker_switch_wakes"

module Samagotchi
  class Worker
    # The agent's approved plugin switches at the end of every turn (plan D,
    # Worker#run_engine_turn's last step), and the wake their results start.
    # Each waiting switch (Plugin::Runtime#take_waiting) runs as the line a
    # person would type (`/reload NAME --to FULLHASH --yes`, `--out --yes`)
    # through #run_command_line with the two flags the worker passes itself
    # for these lines only (ClientId's switch: row is never interactive nor
    # the owner's), announced as a queued command's is; its output, a
    # failure too, waits in @switch_wakes for the next turn (no note now).
    # A canceled or failed turn drops what waited and loads nothing. Writes
    # @switch_wakes; reads @engine, @session, @event_log, @wakes, @turn_flow,
    # @exit_claim.
    module PluginSwitchesPart
      private

      def build_switch_wakes
        @switch_wakes = WorkerSwitchWakes.new(note: ->(note) { @engine.add_context_note(@session, note) },
                                              event_log: @event_log, wakes: @wakes,
                                              awaiting_continue: -> { @turn_flow.awaiting_continue? },
                                              idle: -> { nothing_queued? && !@exit_claim.taken? },
                                              save: -> { save_or_log(:switch_notes) { save_session } })
      end

      # A /continue's turn (ContinueOffer#run_continue_turn): a switch's
      # result that waited (a turn stopped at its step limit still ran its
      # switch, and the open offer held the wake) joins it as a plain note,
      # as a prompt's turn takes it (Worker#run_prompt).
      def run_continue_engine_turn(prompt, **turn_args, &)
        @switch_wakes&.absorb
        run_engine_turn(prompt, **turn_args, &)
      end

      # Whether a switch waits or its result would wake (next_turn_waiting).
      def switch_waiting? = (@engine.respond_to?(:plugin_runtime) && @engine.plugin_runtime&.waiting?) || @switch_wakes&.due?

      # The turn has ended (its end announced, the checkpoint closed, the
      # session saved): run what waited, or drop it after a turn that was
      # canceled or failed.
      def run_waiting_switches(result, error)
        runtime = @engine.respond_to?(:plugin_runtime) && @engine.plugin_runtime
        return unless runtime&.waiting?

        if error || result.nil? || (result.respond_to?(:canceled?) && result.canceled?)
          runtime.drop_waiting.each do |waiting|
            Log.info(:plugins, "plugin_switch_dropped", bundle: waiting.bundle, why: error ? "failed" : "canceled")
            @switch_wakes.add(waiting.bundle, stopped_text(waiting), wake: false)
          end
          return
        end

        runtime.take_waiting.each do |waiting|
          text = begin
            run_switch(waiting)
          ensure
            runtime.release(waiting)
          end
          @switch_wakes.add(waiting.bundle, text)
        end
      end

      # One waiting switch, its rules asked again first.
      # @return [String] its result, for the next turn's note
      def run_switch(waiting)
        if (changed = switch_changed(waiting))
          Log.info(:plugins, "plugin_switch_dropped", bundle: waiting.bundle, why: "changed")
          return changed
        end

        result = nil
        command = QueuedCommand.mint(waiting.line, client_id: ClientId.switch(waiting.bundle))
        result, shown = run_command_line(command, confirm: true, user_ui: true, asked_by: :agent)
        @event_log.synchronize do
          announce_command(command, status: result.status.to_s, output: result.output, changed: Array(result.changed),
                                    confirm: result.confirm)
          shown.each { |event| @event_log.announce(event) }
        end
        save_or_log(:command) { save_session } unless Array(result.changed).empty?
        "#{result.output}\n#{WorkerSwitchWakes::APPROVED}"
      rescue StandardError => e
        Log.exception(:plugins, "plugin_switch_failed", e, bundle: waiting.bundle)
        # Say what is known: a raise after the line ran (its announcement,
        # the save) leaves its answer standing.
        where = result ? "after it ran (its answer: #{result.output.to_s.lines.first.to_s.strip})" : "before it ran"
        "#{waiting.bundle}: the switch raised #{where} (#{e.class}: #{e.message}); `chi self plugins` says what runs now"
      end

      # Why the switch no longer holds (installed or uninstalled since the
      # ask), nil when it does.
      def switch_changed(waiting)
        installed = !InstalledBundles.standing(waiting.bundle).nil?
        return "#{waiting.bundle} was installed meanwhile: the switch did not run; ask again" if waiting.test && installed
        return "#{waiting.bundle} was uninstalled meanwhile: the switch did not run; ask again" if !waiting.test && !installed

        nil
      end

      def stopped_text(waiting)
        what = waiting.out? ? "#{waiting.bundle} was not taken out" : "#{waiting.bundle}@#{waiting.code_hash.to_s[0, 8]} was not loaded"
        "the turn was stopped: #{what}; ask again"
      end

      # A turn nobody typed for the switches' results (#run_wake's rules:
      # counted toward session.max_wakes; a failure that kept nothing leaves
      # the note as a plain one).
      # @return [Boolean] whether a wake turn ran
      def run_switch_wake
        wake = @switch_wakes&.take
        return false unless wake

        Log.info(:worker, "switch_wake_turn", bundles: wake.bundles.join(","), in_a_row: @wakes.count!)
        run_wake(origin: wake.origin, failed: "a plugin switch's result", kept: "Its note stays for the user's next message.",
                 mark: wake)
        true
      end
    end
  end
end
