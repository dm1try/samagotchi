# frozen_string_literal: true

require_relative "../tool_names"

module Samagotchi
  class RunningNow
    # A Job as what a person reads, in one place for the page and the
    # terminal: its row (GET running's, spec/shared/running_now.json) and the
    # words of a time. running_now_model.js has the JS twin of .time.
    module Words
      # The longest name of a task in "waits for task …", its "…" included.
      TASK_NAME_CHARS = 60
      # A whole session id: only that can be linked, a prefix can't.
      SESSION_ID = /\A\h{8}(?:-\h{4}){3}-\h{12}\z/
      private_constant :SESSION_ID

      module_function

      # @param job [Job]
      # @param jobs [Array<Job>] the whole list: a turn's line names the task
      #   it waits for by that task's label
      # @param live [Boolean] false: no worker runs, so nothing can be stopped
      # @return [Hash]
      def row(job, jobs:, live: true)
        detail, link = detail(job, jobs, live)
        {
          id: job.id, parent: job.parent, label: label(job), code: code?(job), detail: detail, waits: !job.waits_for.nil?,
          link_session_id: link, state: job.state.to_s, elapsed_ms: job.elapsed_ms, stop: live && job.stop, pid: job.pid
        }
      end

      # "0:41", "59:59", "1 h 12 min", "6 d 2 h": parts are cut, never
      # rounded up; "" when it isn't known.
      # @param elapsed_ms [Integer, nil]
      def time(elapsed_ms)
        return "" if elapsed_ms.nil?

        minutes, seconds = (elapsed_ms / 1000).divmod(60)
        hours, minutes = minutes.divmod(60)
        return format("%d:%02d", minutes, seconds) if hours.zero?
        return "#{hours} h #{minutes} min" if hours < 24

        days, hours = hours.divmod(24)
        "#{days} d #{hours} h"
      end

      def kind(job) = job.id.split(":", 2).first

      # A `!` command reads the same however it was typed ("!ls", "!  ls").
      def label(job) = kind(job) == "command" ? job.label.sub(/\A!?\s*/, "! ") : job.label

      # Whether the label is a command line, drawn as code.
      def code?(job)
        case kind(job)
        when "command" then true
        when "task" then !job.unreadable
        when "step" then job.tool == ToolNames::Execute::NAME
        else false
        end
      end

      # @return [Array(String, String or nil)] the line under the label, and
      #   the session it links to
      def detail(job, jobs, live)
        return wait_words(job, jobs) if job.waits_for

        [case kind(job)
         when "turn" then job.step ? "step #{job.step}" : ""
         when "step" then "#{job.tool}, started by the model"
         when "command" then "started by #{job.actor == "client" ? "you" : job.actor}, the next message waits for it"
         when "task" then task_words(job, live)
         when "init" then "setup of #{job.actor}"
         when "service" then "service, started by the #{job.actor} bundle"
         else ""
         end, nil]
      end

      def task_words(job, live)
        return "task, record unreadable" if job.unreadable
        return "task, may still be running" if job.state == :unknown

        "task, started by #{job.actor == "client" ? "you" : "the model"}#{"; start the session to stop it" if !live && job.state == :running}"
      end

      def wait_words(job, jobs)
        what, id = job.waits_for.split(":", 2)
        case what
        when "task" then ["waits for task #{task_name(id, jobs)}", nil]
        when "answer" then ["waits for your answer", nil]
        when "relay" then ["waits for an answer in #{id[0, 8]}", linkable(id)]
        else
          return ["waits for a #{what}", nil] unless id

          ["waits for #{asked?(job, jobs) ? "session" : "delegate"} #{id[0, 8]}", linkable(id)]
        end
      end

      # The task's own label, or its short id when the list doesn't have its
      # command.
      def task_name(id, jobs)
        task = jobs.find { |job| job.id == "task:#{id}" && !job.unreadable }
        return id.split("-").last[0, 8] unless task

        task.label.length > TASK_NAME_CHARS ? "#{task.label[0, TASK_NAME_CHARS - 1]}…" : task.label
      end

      # Whether the wait is an ask_session's: that session is no delegate.
      def asked?(job, jobs)
        [job, *jobs.select { |step| step.parent == job.id }].any? { |step| step.waits_for == job.waits_for && step.tool == ToolNames::AskSession::NAME }
      end

      def linkable(id) = SESSION_ID.match?(id) ? id : nil

      private_class_method :kind, :label, :code?, :detail, :task_words, :wait_words, :task_name, :asked?, :linkable
    end
  end
end
