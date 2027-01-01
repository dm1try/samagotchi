# frozen_string_literal: true

require_relative "../../continue_line"
require_relative "../../session_access"
require_relative "../../session_continue"
require_relative "../../session_manager"

module Samagotchi
  class TerminalUI
    class AttachedLoop
      # /continue [TASK] (ContinueLine) in the attached loop: the next link of
      # the session's chain, made as the page's continue → makes it
      # (SessionAccess#create), then this loop ends and its
      # AttachLauncher attaches the same window to the new link (#onward).
      # Reads @as_parent, @client, @continue_offer, @link, @question, @reader,
      # @screen, @wait_at_eof; writes @onward and @set_aside.
      # Calls the loop helpers #detach, #echo_answer and #persist_recent_history.
      module Continuing
        # Where the window goes after a /continue.
        # @!attribute session_id [String] the new link
        # @!attribute prompt [String, nil] the TASK, its first message
        # @!attribute draft [String, nil] what its input starts with, unsent
        Onward = Data.define(:session_id, :prompt, :draft)

        # An agent's own terminal, or lines from a pipe: no person typed it.
        CONTINUE_TYPED_ONLY = "/continue is for a person at a terminal, not for an agent or a pipe"

        # Seconds for the new link's worker to come up; the attach that
        # follows says what is wrong with one that doesn't.
        NEW_WORKER_WAIT = 10.0

        private

        # @return [Symbol, nil] :detach to end the loop, nil when it was
        #   refused: the line goes back into the input
        def continue_session(text)
          # A ? prompt's read left no echo.
          echo_answer(text) if @question || @continue_offer
          return not_continued(text, CONTINUE_TYPED_ONLY, keep: false) if @as_parent || @wait_at_eof

          task = ContinueLine.task(text)
          return not_continued(text, ContinueLine::STEP_LIMIT) if ContinueLine.answer?(task)

          @screen.commit("(continuing in a new session…)")
          access = @link.session_access
          go_on(task, access.create(SessionAccess::NewSession.new(prompt: nil, idle: true, continues: @client.session_id)), access)
        rescue SessionContinue::Refused => e
          # Continued already (another UI, a schedule): that link, the TASK
          # in its input, as the page opens it.
          return go_to(e.ids.first, draft: task, line: "#{e.message.split(";").first}: opening that one") if e.reason == :continued && e.ids.first

          not_continued(text, e.message)
        rescue SessionManager::ArchiveRefused => e
          not_continued(text, e.reason == :offer ? ContinueLine::STEP_LIMIT : e.message)
        rescue StandardError, Interrupt => e
          not_continued(text, e.is_a?(Interrupt) ? "interrupted" : e.message)
        end

        # @param created [Session, SessionAccess::Created] the new link
        def go_on(task, created, access)
          await_link(created.id, access)
          moved = Array(created.moved_children).size
          short = @client.session_id[0, 8]
          line = ["Continued #{short} in #{created.id[0, 8]}", "#{short} is archived",
                  ("#{moved} open #{moved == 1 ? "delegate" : "delegates"} moved" if moved.positive?),
                  created.moved_context&.words, created.model_warning].compact.join("; ")
          go_to(created.id, prompt: task, draft: @reader&.typed_text, line: line)
        end

        # The link exists by now: nothing here may read as "not continued".
        def await_link(id, access)
          access.await_worker(id, timeout: NEW_WORKER_WAIT)
        rescue StandardError, Interrupt => e
          Log.exception(:attached, "continue_await_failed", e, session_id: id)
        end

        # @return [Symbol] :detach
        def go_to(session_id, line:, prompt: nil, draft: nil)
          blank = ->(text) { text.to_s.strip.empty? ? nil : text }
          @onward = Onward.new(session_id: session_id, prompt: blank.call(prompt), draft: blank.call(draft))
          detach(line)
        end

        # @return [nil]
        def not_continued(text, why, keep: true)
          @screen.commit("not continued: #{why}")
          return nil unless keep

          # An open question has the input: the line waits with what was
          # typed before it (#close_question).
          if @question || @continue_offer
            @set_aside ||= text
          else
            @reader&.put_back(text)
          end
          nil
        end
      end
    end
  end
end
