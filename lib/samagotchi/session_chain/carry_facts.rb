# frozen_string_literal: true

require "json"
require_relative "carry_git"
require_relative "../answer_tail"
require_relative "../answer_text"
require_relative "../client_id"
require_relative "../config"
require_relative "../git_head"
require_relative "../llm_context_side"
require_relative "../llm_context_stale"
require_relative "../log"
require_relative "../message_time"
require_relative "../recap_store"
require_relative "../session"
require_relative "../session_inbox"
require_relative "../session_messages"
require_relative "../speaker"
require_relative "../task_files"
require_relative "../task_transcript"
require_relative "../tools/task_record"
require_relative "../tools/tool_path"
require_relative "../turn_note"
require_relative "../working_set"

module Samagotchi
  module SessionChain
    # What a continue knows of the link it continues, read from its files and
    # from git, with no model: the facts CarryText writes the new link's notes
    # from. It only reads. Each part fails alone: an error leaves it out, is
    # logged (continue_carry_part_failed), and the continue goes on.
    #
    # Everything is read through LLMContextView.side, so what the user hid or
    # masked is in no fact.
    #
    # What the link's own carry notes hold as data (ContextNote's +carried+:
    # the owner's messages and the open files of the links before it) is read
    # too, also from a note its worker never took in, so a rule given in the
    # first link reaches every later one.
    class CarryFacts
      # The most files git is asked about, newest first.
      FILES_ASKED = 300
      # The most open files a note holds as data for the next continue.
      FILES_CARRIED = 100
      CHANGES = %w[write edit].freeze
      # The file states that are work still open in a repository: a later
      # link is told of them again until they are committed.
      OPEN_STATES = %i[changed new deleted unknown].freeze
      # Whose messages are counted, not copied.
      NOT_OTHERS = %i[owner chi plugin model tool].freeze

      # A message the owner wrote: its +text+, its time (+at+, iso8601, or
      # nil) and the link it was written in (+from+, 8 characters). +early+:
      # an earlier note left messages out after it, so it stands before the
      # words that say so, in every later note too.
      Message = Data.define(:text, :at, :from, :early) do
        def initialize(early: false, **fields) = super

        def self.from_h(data)
          return nil unless data.is_a?(Hash) && !data["text"].to_s.strip.empty?

          new(text: data["text"].to_s, at: data["at"], from: data["from"].to_s, early: data["early"] == true)
        end

        def to_data = { "text" => text, "at" => at, "from" => from, "early" => early || nil }.compact
      end

      # How the last turn ended, when it failed: +line+, its failure in a
      # sentence; +steps+, the tool steps of it that were taken out of the
      # conversation (nil: none were).
      Failure = Data.define(:line, :steps)

      # A file a link wrote or edited: +git+ (CarryGit::State) and the link
      # that changed it when it is an older one (+from+, 8 characters).
      ChangedFile = Data.define(:git, :from) do
        def path = git.path
        def state = git.state
        def to_data(own) = { "path" => path, "from" => from || own }
      end

      # A background task: +state+ "running", or how it ended.
      Task = Data.define(:id, :command, :cwd, :log, :state, :running)

      # A session's last word: the text of AnswerTail's newest bubble as the
      # user saw it (AnswerText.visible: no thought, a cut-off one neither),
      # unless that bubble is a step of a turn (it asked for tools), old text
      # a later turn never replaced (one that failed or was cut before it
      # answered) or a thought alone. A cut reply keeps its "[interrupted]":
      # that is what happened. A `!shell` line after it leaves it the last
      # word. A hidden or masked answer is read as the model reads it, a
      # dropped step left out (LLMContextView.side_text).
      # @param messages [Array<Hash>]
      # @return [String, nil]
      def self.last_answer(messages)
        messages = LLMContextView.side_text(messages)
        found = AnswerTail.find(messages)
        return nil unless found && found[:content].is_a?(String) && Array(found[:tool_calls]).empty?

        at = messages.rindex { |entry| entry.equal?(found) }
        return nil if messages[(at + 1)..].any? { |entry| entry[:role].to_s == "tool_response" || Speaker.turn_opening?(entry) }

        text = AnswerText.visible(found[:content])
        text unless text.empty?
      end

      # @return [Session] the previous link as its file has it
      attr_reader :previous

      # @param previous [Session] read again from its file (a turn may have
      #   ended since it was loaded)
      # @param delegates [#call] the delegates that move to the new link
      #   (ChildrenStatus::Child), and
      # @param task_lives [#call] (task id, folder) whether a task's process
      #   runs: both read by the caller, so this class needs neither the
      #   sessions' listing nor their manager
      # @param git [CarryGit] a spec's own
      def initialize(previous, state_dir:, delegates:, task_lives:, git: CarryGit.new)
        @state_dir = state_dir
        @delegates_of = delegates
        @task_lives = task_lives
        @git = git
        @previous = previous
        # When its file can't be read any more: what was read before the archive.
        @stored = Array(previous.messages)
        part(:session) do
          @previous = Session.load(previous.id, state_dir: state_dir)
          @stored = Array(@previous.messages)
        end
      end

      def id = @previous.id
      def short_id = id[0, 8]
      def cwd = @previous.working_directory.to_s
      def branch = @branch ||= GitHead.branch(cwd)

      # @return [Failure, nil]
      def failure
        @failure ||= part(:failure) do
          index = TurnNote.trailing_index(messages)
          entry = index && messages[index]
          line = entry && failure_line(entry)
          line && Failure.new(line: line, steps: (lost(entry)[:steps] if after_steps?(entry)))
        end
      end

      # The failed turns before the last one's own that were taken out of the
      # conversation: how many tool steps each had.
      # @return [Array<Integer>]
      def earlier_lost
        @earlier_lost ||= part(:lost_turns, fallback: []) do
          tail = TurnNote.trailing_index(messages)
          messages.each_with_index.filter_map do |entry, index|
            steps = lost(entry)[:steps]
            steps unless index == tail && after_steps?(entry)
          end
        end
      end

      # The owner's message the last turn failed on, which went back to them.
      # Session#last_prompt is every turn's, so only an owner's turn counts
      # (LastTurn#origin), and a worker's crash writes its reason there.
      # @return [String, nil]
      def unanswered
        @unanswered ||= part(:unanswered) do
          text = @previous.last_prompt.to_s.strip
          text unless text.empty? || !TurnNote.restored_failure(messages) || !owners_turn? || hidden_text?(text)
        end
      end

      # The files the chain's links changed, newest first.
      # @return [Array<ChangedFile>]
      def files
        @files ||= part(:files, fallback: []) do
          changed = own_files.to_h { |path| [path, nil] }
          carried("files").each do |file|
            path = file["path"].to_s
            changed[path] = file["from"].to_s unless path.empty? || changed.key?(path)
          end
          states = @git.states(changed.keys.first(FILES_ASKED))
          states.values_at(*changed.keys.first(FILES_ASKED)).map { |state| ChangedFile.new(git: state, from: changed[state.path]) }
        end
      end

      # The background tasks that run, then those that ended and were never
      # looked at, each newest first.
      # @return [Array<Task>]
      def tasks
        @tasks ||= part(:tasks, fallback: []) do
          ids = (TaskTranscript.created_ids_in(messages) + messages.flat_map { |entry| Array(lost(entry)[:tasks]).map(&:to_s) }).uniq
          ended = TaskTranscript.ended_ids_in(messages)
          found = ids.reverse.filter_map { |task_id| task(task_id) }
          running, over = found.partition(&:running)
          running + over.reject { |task| ended.include?(task.id) }
        end
      end

      # @return [Array<ChildrenStatus::Child>]
      def delegates
        @delegates ||= part(:delegates, fallback: []) { Array(@delegates_of.call) }
      end

      # The owner's messages in the chain, oldest first: the ones this link's
      # note holds from the links before it, then its own. One sent again
      # word for word is here once, where it was written last.
      # @return [Array<Message>]
      def owner_messages
        @owner_messages ||= part(:messages, fallback: []) do
          own = messages.filter_map { |entry| owner_message(entry) }
          older = carried("messages").filter_map { |data| Message.from_h(data) }
          (older + own).reverse.uniq(&:text).reverse
        end
      end

      # How many of the owner's messages earlier notes left out.
      # @return [Integer]
      def left_out
        @left_out ||= part(:messages, fallback: 0) { carry_data.sum { |data| data["left_out"].to_i } }
      end

      # How many messages of this link others wrote: agents, schedules,
      # other sessions, people the owner invited.
      # @return [Integer]
      def others
        @others ||= part(:messages, fallback: 0) do
          messages.count { |entry| entry.is_a?(Hash) && (!NOT_OTHERS.include?(Speaker.of(entry)) || others_opening?(entry)) }
        end
      end

      # @return [Hash, nil] RecapStore.read's
      def recap
        @recap ||= part(:recap) { RecapStore.read(session_dir) }
      end

      # The turns that came after the recap was written, a failed one that
      # was taken out of the conversation included.
      # @return [Integer]
      def turns_after_recap
        @turns_after_recap ||= part(:recap, fallback: 0) do
          covered = recap && recap[:covered]
          next_ones = covered.is_a?(Integer) ? messages.drop(covered) : []
          next_ones.count { |entry| Speaker.turn_opening?(entry) || !lost(entry).empty? }
        end
      end

      # The link's last word (.last_answer); nil with
      # session.carry_last_answer off.
      # @return [String, nil]
      def last_answer
        @last_answer ||= part(:last_answer) do
          self.class.last_answer(@stored) if Config.get("session.carry_last_answer")
        end
      end

      # The file the link's conversation is in, for the model to read; nil
      # when it holds text the user hid or masked (an edit never changes what
      # is saved).
      # @return [String, nil]
      def messages_file
        part(:messages_file) do
          saved_file if LLMContextView.hidden_edits(@stored).empty?
        end
      end

      private

      def part(name, fallback: nil)
        yield
      rescue StandardError => e
        Log.warn(:worker, "continue_carry_part_failed", sid: id, part: name, error: e.class.name, msg: e.message)
        fallback
      end

      def session_dir = Session.session_dir(id, state_dir: @state_dir)

      def saved_file
        path = Session.session_file(id, state_dir: @state_dir)
        log = JSON.parse(File.read(path))[SessionMessages::LOG_KEY]
        path = File.join(session_dir, SessionMessages::Generation.from(log).file) if log
        path if File.file?(path)
      end

      # The conversation with what is hidden left out of each entry, in its
      # places (LLMContextView.side).
      def messages = @messages ||= LLMContextView.side(@stored)

      # The data of the carry notes this link holds, and of one that still
      # waits in its folder (a link continued before it ever started).
      # @return [Array<Hash>]
      def carry_data
        @carry_data ||= begin
          waiting = SessionInbox.find_new_note_files(session_dir).filter_map { |file| SessionInbox.read_note(file) }
          (messages + waiting).filter_map do |note|
            note[:carried] if note.is_a?(Hash) && note[:carried].is_a?(Hash)
          end
        end
      end

      def carried(key) = carry_data.flat_map { |data| Array(data[key]) }.grep(Hash)

      # A rolled-back turn's facts ({steps:, files:, tasks:}), {} for none.
      def lost(entry) = TurnNote.lost_of(entry) || {}

      def after_steps?(entry)
        entry[:content].to_s.start_with?("#{TurnNote::OPEN}#{TurnNote::FAILED_AFTER}") && !lost(entry).empty?
      end

      # A failed turn's sentence: short for one whose message went back (the
      # note has the message, the files and the tasks in parts of their own),
      # else the turn note's own words.
      def failure_line(entry)
        marked = TurnNote.failure(entry)
        return marked[:summary] if marked && TurnNote.restored_failure(messages)

        text = entry[:content].to_s
        return nil unless text.start_with?("#{TurnNote::OPEN}#{TurnNote::FAILED}", "#{TurnNote::OPEN}#{TurnNote::FAILED_AFTER}")

        text.delete_prefix(TurnNote::OPEN).delete_suffix(TurnNote::CLOSE)
      end

      def owners_turn?
        return false if @previous.status == Session::STATUS_ERROR

        last = @previous.last_turn
        last.nil? || (Speaker.sender_author(last.author).nil? && [nil, "client"].include?(last.origin))
      end

      # Whether +text+ is a message the user hid or masked in this link.
      def hidden_text?(text)
        messages.each_with_index.any? do |entry, index|
          LLMContextView.hidden?(entry) && LLMContextView.user_text(@stored[index]).strip == text
        end
      end

      # The files this link's own calls and its rolled-back turns changed,
      # absolute, newest first.
      def own_files
        found = LLMContextStale.paired_runs(messages).filter_map do |run|
          next if !CHANGES.include?(run.call[:name].to_s) || WorkingSet.failed?(run.text)

          file = LLMContextStale.file_run(run.index, run.ref, run.call, run.text, cwd, run.step)
          [run.index, file.path] if file
        end
        messages.each_with_index do |entry, index|
          Array(lost(entry)[:files]).reverse_each { |file| found << [index, File.expand_path(Tools::ToolPath.normalize(file.to_s), cwd)] }
        end
        found.sort_by.with_index { |(index, _), order| [index, order] }.reverse.map(&:last).uniq
      end

      def owner_message(entry)
        return nil unless entry.is_a?(Hash) && entry[:role].to_s == "user" && Speaker.of(entry) == :owner
        return nil if LLMContextView.left_out?(entry) || Speaker.closed_sender?(entry[:client_id])

        text = LLMContextView.user_text(entry).strip
        Message.new(text: text, at: MessageTime.of(entry), from: short_id) unless text.empty?
      end

      # An agent's or a schedule's opening, which Speaker reads as the
      # owner's (it runs as one).
      def others_opening?(entry) = Speaker.of(entry) == :owner && Speaker.closed_sender?(entry[:client_id])

      # @return [Task, nil] nil for no such task here
      def task(task_id)
        return nil unless TaskFiles::TASK_ID.match?(task_id)

        folder = File.join(cwd, TaskFiles::TASKS_DIR, task_id)
        file = File.join(folder, TaskFiles::METADATA_FILENAME)
        return nil unless File.file?(file)

        record = Tools::TaskRecord.from_file(JSON.parse(File.read(file))) or return nil
        running = record.running? && @task_lives.call(task_id, cwd)
        Task.new(id: task_id, command: record.command.to_s, cwd: record.cwd.to_s, running: running,
                 log: File.expand_path(record.output_path.to_s, cwd), state: running ? "running" : ended_state(record, folder))
      rescue JSON::ParserError, SystemCallError
        nil
      end

      def ended_state(record, folder)
        return "stopped" if record.status == "stopped"

        code = record.exit_code
        file = File.join(folder, TaskFiles::EXIT_CODE_FILENAME)
        code ||= Integer(File.read(file).strip, 10, exception: false) if File.file?(file)
        code ? "ended, exit #{code}" : "ended"
      end
    end
  end
end
