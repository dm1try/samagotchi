# frozen_string_literal: true

require_relative "queueing"

module Samagotchi
  class TerminalUI
    class AttachedLoop
      # The session commands of every UI as they wait, start and run: one that
      # waits says for what, a shell command (`!cmd`) has its line when it
      # starts, and no line is printed twice (@shown_command_ids: an older
      # worker sends no start, its line comes with its command_ran).
      # Reads @first_command_id, @screen; writes @queued_ids, @shell_running,
      # @shown_command_ids.
      # Calls the loop helpers #first_command_flag, #own? and #prompt_line.
      module ShellCommands
        AFTER_COMMAND_NOTE = "(queued: runs after this command)"

        private

        # A command queued for after the running turn, or behind a running
        # shell command (command_queued with waits): its line now (another
        # client's) and a note. It comes again when what it waits for changes.
        def command_waits(event)
          @queued_ids << event[:command_id]
          after_command = event[:waits] == "command_end"
          note = after_command ? AFTER_COMMAND_NOTE : Queueing::QUEUED_NOTE
          shown = !@shown_command_ids.add?(event[:command_id])
          if own?(event[:client_id])
            note = first_command_queued(after_command ? "command" : "turn") if event[:command_id] == @first_command_id
            return @screen.commit(note)
          end

          @screen.commit("#{prompt_line(event[:client_id], event[:line])} #{note}") unless shown
        end

        def first_command_queued(what)
          "(#{first_command_flag} queued: applies after the running #{what})"
        end

        # A shell command runs now: another client's line, its output to come.
        def command_started(event)
          @queued_ids.delete(event[:command_id])
          @shell_running = event[:command_id]
          show_command_line(event)
        end

        def shell_ended(event)
          @shell_running = nil if @shell_running == event[:command_id]
        end

        # Another client's command, printed once.
        def show_command_line(event, prefix: "")
          return if own?(event[:client_id]) || !@shown_command_ids.add?(event[:command_id])

          @screen.commit("#{prefix}#{prompt_line(event[:client_id], event[:line])}")
        end

        # The commands a join (or a resync) finds: the shell command that
        # runs, then the ones waiting.
        def show_snapshot_commands(snapshot)
          running = snapshot[:running_command]
          @shell_running = running&.dig(:command_id)
          show_command_line(running, prefix: "running ") if running
          @queued_ids.clear
          Array(snapshot[:queued_commands]).each do |entry|
            @queued_ids << entry[:command_id]
            next unless @shown_command_ids.add?(entry[:command_id])

            @screen.commit("queued #{prompt_line(entry[:client_id], entry[:line])}")
          end
        end
      end
    end
  end
end
