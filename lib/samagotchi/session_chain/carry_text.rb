# frozen_string_literal: true

require "time"
require_relative "../message_time"
require_relative "../redact"
require_relative "../session_inbox"

module Samagotchi
  module SessionChain
    # The notes a new link starts with, written from CarryFacts: first where
    # the work is (the link it continues, a failed last turn and the message
    # it didn't answer, open files, tasks, delegates, how to read more), then
    # what was said (the owner's messages, the recap, the last answer). A part
    # with nothing to say is left out.
    #
    # Each note stays within SessionInbox::NOTE_MAX_BYTES, in bytes: the inbox
    # refuses a longer one, and a continue writes them after the archive. What
    # is shortened first is fixed, and every cut says so:
    #   1. delegates, tasks, files (to fewer lines, LIST_STEPS), then the
    #      unanswered message;
    #   2. the recap, then the last answer; the owner's messages have a
    #      limit of their own (MESSAGES_CHARS, MESSAGES_BYTES).
    #
    # Everything passes Redact before it is cut, so no cut leaves a piece of a
    # secret it would have known.
    class CarryText
      # A note as SessionInbox.write_note takes it. +carried+: what the next
      # continue passes on (ContextNote's key).
      Note = Data.define(:text, :carried) do
        def to_h = super.compact
      end

      MAX_BYTES = SessionInbox::NOTE_MAX_BYTES
      # The most lines of each list, and what it is cut to when the note is
      # full, in the order they are cut.
      LIST_STEPS = { delegates: [20, 10, 5, 0], tasks: [20, 10, 5], files: [40, 20, 10, 5] }.freeze
      # One line of a list: a path, a command.
      LINE_CHARS = 200
      COMMAND_CHARS = 120
      TITLE_CHARS = 80
      FAILURE_CHARS = 2000
      UNANSWERED_CHARS = 6000

      # The owner's messages: all of them together, in characters and bytes.
      MESSAGES_CHARS = 9000
      MESSAGES_BYTES = 10 * 1024
      # Over the limit a longer one is cut to this, then the chain's first
      # ones and the newest stay.
      MESSAGE_CHARS = 1500
      MESSAGE_BYTES = 2000
      FIRST_KEPT = 3

      RECAP_CHARS = 8000
      # A recap with less room than this is left out.
      RECAP_MIN_BYTES = 200
      NO_RECAP = "It left no recap."
      # A wrap-up closes on what comes next, so a longer answer keeps its end.
      LAST_ANSWER_CHARS = 4000
      LAST_ANSWER_HEAD = "Its last answer:\n"
      # The "…" that marks a cut, in bytes.
      CUT_MARK_BYTES = 3

      # How a file's state reads (CarryGit::State).
      STATE_WORDS = { changed: "changed", new: "new", deleted: "deleted", ignored: "ignored by git", gone: "gone",
                      no_git: "not in a git repository", unknown: "git didn't answer" }.freeze
      # As it is: the owner's home stays a path the model can open.
      VIEWER = Redact::Viewer.new(home: "")

      # The notes of +facts+; the head alone when they can't be written, so
      # a continue never fails on them.
      # @return [Array<Note>] one or two
      def self.notes(facts)
        new(facts).notes
      end

      # The first words: which session the new one continues.
      def self.head(previous)
        started = MessageTime.date_clock(previous.created_at) || previous.created_at
        "This session continues #{previous.id[0, 8]} (#{started}), the previous link of its chain."
      end

      # At most +max+ bytes of +text+'s start, cut on a character.
      def self.keep_start(text, max)
        return text if text.bytesize <= max

        "#{text.byteslice(0, [max - CUT_MARK_BYTES, 0].max).scrub("")}…"
      end

      # +text+'s end: at most +chars+ characters and +max+ bytes, with the
      # "…" of a cut; nil when no character fits.
      def self.keep_end(text, max, chars: LAST_ANSWER_CHARS)
        return nil if max <= CUT_MARK_BYTES

        text = "…#{text[(1 - chars)..]}" if text.length > chars
        return text if text.bytesize <= max

        kept = text.byteslice(-(max - CUT_MARK_BYTES), max - CUT_MARK_BYTES).scrub("")
        kept.empty? ? nil : "…#{kept}"
      end

      def initialize(facts)
        @facts = facts
      end

      def notes = [work_note, words_note].compact

      # ── Where the work is ──────────────────────────────────────────────

      def work_note
        limits = LIST_STEPS.transform_values(&:first)
        text = work_text(limits)
        LIST_STEPS.each do |name, steps|
          steps.drop(1).each do |limit|
            break if text.bytesize <= MAX_BYTES

            text = work_text(limits.merge!(name => limit))
          end
        end
        over = text.bytesize - MAX_BYTES
        text = work_text(limits, unanswered_bytes: [shown_unanswered.bytesize - over, 0].max) if over.positive? && unanswered_text
        open = @facts.files.select { |file| CarryFacts::OPEN_STATES.include?(file.state) }.first(CarryFacts::FILES_CARRIED)
        Note.new(text: self.class.keep_start(text, MAX_BYTES),
                 carried: open.empty? ? nil : { "files" => open.map { |file| file.to_data(@facts.short_id) } })
      end

      def work_text(limits, unanswered_bytes: nil)
        [head_part, failure_part, unanswered_part(unanswered_bytes), files_part(limits[:files]), tasks_part(limits[:tasks]),
         delegates_part(limits[:delegates]), more_part].compact.join("\n\n")
      end

      def head_part
        branch = @facts.branch
        "#{self.class.head(@facts.previous)} What follows is background from chi: facts it collected, not a request. " \
          "Working folder: #{@facts.cwd}#{", branch #{branch}" if branch}."
      end

      def failure_part
        failure = @facts.failure
        lost = @facts.earlier_lost
        parts = []
        if failure
          line = short(clean(one_line(failure.line)), FAILURE_CHARS)
          parts << (failure.steps ? "Its last turn failed after #{count(failure.steps, "tool step")}: #{line}" : "Its last turn failed: #{line}")
        end
        unless lost.empty?
          parts << "#{count(lost.size, failure ? "earlier turn" : "turn")} failed#{" too" if failure} " \
                   "(#{count(lost.sum, "tool step")})"
        end
        return nil if parts.empty?

        text = parts.map { |part| part.end_with?(".") ? part : "#{part}." }.join(" ")
        return text unless failure&.steps || lost.any?

        "#{text} Those steps were taken out of the conversation, but what they did stays: check it before you do the work again."
      end

      def unanswered_text = @unanswered_text ||= @facts.unanswered && clean(@facts.unanswered)

      def shown_unanswered(bytes = MAX_BYTES) = cut_start(unanswered_text, chars: UNANSWERED_CHARS, bytes: bytes)

      def unanswered_part(bytes)
        return nil unless unanswered_text

        "The user's message that got no answer, word for word (it went back to them, and they may send it again):\n#{shown_unanswered(bytes || MAX_BYTES)}"
      end

      def files_part(limit)
        files = @facts.files
        return nil if files.empty?

        clean_ones, open = files.partition { |file| file.state == :clean }
        gone, open = open.partition { |file| file.state == :folder_gone }
        lines = file_lines(open, limit) + gone_lines(gone, limit)
        head = if lines.empty? then "All files it wrote or edited with its file tools are committed, or back as they were."
               else "Files it wrote or edited that are not committed, or gone, newest first:"
               end
        tail = []
        unless lines.empty? || clean_ones.empty?
          tail << "#{count(clean_ones.size, "other file")} it changed #{clean_ones.size == 1 ? "is" : "are"} committed, or back as before."
        end
        [head, *lines, [*tail, "Shell commands may have changed more."].join(" ")].join("\n")
      end

      # Grouped by repository or work tree, in the order of each one's newest file.
      def file_lines(open, limit)
        lines = open.first(limit).group_by { |file| [file.git.root, file.git.branch] }.flat_map do |(root, branch), group|
          place = root ? "In #{root}#{", branch #{branch}" if branch}:" : "Elsewhere:"
          [clean(place), *group.map { |file| file_line(file) }]
        end
        more = open.size - limit
        lines << "and #{more} more" if more.positive?
        lines
      end

      def file_line(file)
        words = [STATE_WORDS.fetch(file.state), ("by link #{file.from}" if file.from)].compact.join(", ")
        "- #{line(file.git.shown, keep: :end)} (#{words})"
      end

      def gone_lines(gone, limit)
        folders = gone.group_by { |file| file.git.root }
        lines = folders.first(limit).map { |root, group| "- the folder #{line(root, keep: :end)} is gone, with #{count(group.size, "file")} it changed there" }
        more = folders.size - limit
        lines << "and #{count(more, "more folder")} gone" if more.positive?
        lines
      end

      def tasks_part(limit)
        running, ended = @facts.tasks.partition(&:running)
        return nil if running.empty? && ended.empty?

        shown = (running + ended).first(limit)
        lines = []
        add_tasks(lines, "Background tasks it started that still run (this session is not told when they end; task_get <id> looks):",
                  running & shown)
        add_tasks(lines, "Background tasks it started that ended, their result not read yet:", ended & shown)
        more = running.size + ended.size - shown.size
        lines << "and #{more} more (task_list)" if more.positive?
        lines.join("\n")
      end

      def add_tasks(lines, head, tasks)
        lines << head << tasks.map { |task| task_line(task) } unless tasks.empty?
      end

      def task_line(task)
        command = short(clean(one_line(task.command)), COMMAND_CHARS)
        state = " (#{task.state})" unless task.running
        "- #{task.id}#{state}: #{command} · in #{line(task.cwd, keep: :end)} · log #{line(task.log, keep: :end)}"
      end

      def delegates_part(limit)
        delegates = @facts.delegates
        return nil if delegates.empty?

        lines = delegates.first(limit).map do |child|
          "- #{child.id} (#{child.state}): #{short(clean(one_line(child.title)), TITLE_CHARS)} · in #{line(child.cwd, keep: :end)}"
        end
        more = delegates.size - lines.size
        lines << "and #{more} more" if more.positive?
        ["Delegates that are now this session's:", *lines].join("\n")
      end

      def more_part
        file = @facts.messages_file
        "To read more: that session's id is #{@facts.id}#{"; its conversation is saved as JSON in #{file}" if file}."
      end

      # ── What was said ──────────────────────────────────────────────────

      def words_note
        shown, left_out = fit_messages
        text = [messages_part(shown, left_out), others_part].compact.join("\n\n")
        answer = @facts.last_answer && clean(@facts.last_answer)
        recap = @facts.recap && clean(@facts.recap[:text].to_s.strip)
        return nil if text.empty? && answer.nil? && recap.nil?

        room = MAX_BYTES - text.bytesize - LAST_ANSWER_HEAD.bytesize - (recap ? RECAP_MIN_BYTES : NO_RECAP.bytesize) - 4
        answer &&= self.class.keep_end(answer, room)
        answer &&= "#{LAST_ANSWER_HEAD}#{answer}"
        recap = recap_part(recap, room: MAX_BYTES - text.bytesize - answer.to_s.bytesize - 4)
        text = [text, recap, answer].reject { |part| part.nil? || part.empty? }.join("\n\n")
        Note.new(text: self.class.keep_start(text, MAX_BYTES), carried: words_data(shown, left_out))
      end

      # The messages as shown, and the one that got no answer (the first note
      # has it): the next link may find it nowhere else.
      def words_data(shown, left_out)
        rows = shown.each_with_index.map { |message, index| message.with(early: left_out.positive? && index < early_count).to_data }
        if unanswered_text && shown.none? { |message| message.text == unanswered_text }
          rows << { "text" => cut_start(unanswered_text, chars: MESSAGE_CHARS, bytes: MESSAGE_BYTES),
                    "at" => @facts.previous.last_turn&.ended_at, "from" => @facts.short_id }.compact
        end
        rows.empty? && left_out.zero? ? nil : { "messages" => rows, "left_out" => left_out }
      end

      # The owner's messages that fit, oldest first, and how many were left
      # out, here and in earlier notes.
      # @return [Array(Array<CarryFacts::Message>, Integer)]
      def fit_messages
        @fit_messages ||= begin
          all = @facts.owner_messages.map { |message| message.with(text: clean(message.text)) }
          kept = fits?(all) ? all : first_and_newest(all.map { |message| message.with(text: cut_start(message.text, chars: MESSAGE_CHARS, bytes: MESSAGE_BYTES)) })
          [kept, all.size - kept.size + @facts.left_out]
        end
      end

      def fits?(messages)
        texts = messages.map { |message| message_text(message) }
        texts.sum(&:length) <= MESSAGES_CHARS && texts.sum(&:bytesize) <= MESSAGES_BYTES
      end

      def first_and_newest(all)
        kept = all.first(early_count)
        newest = []
        all.drop(early_count).reverse_each do |message|
          break unless fits?([*kept, message, *newest])

          newest.unshift(message)
        end
        kept + newest
      end

      # How many messages stand before the place where some were left out: the
      # ones an earlier note kept there (one the owner sent again since is not
      # among them: it counts where it was written last), else the first ones.
      def early_count
        messages = @facts.owner_messages
        @facts.left_out.positive? ? messages.count(&:early) : [FIRST_KEPT, messages.size].min
      end

      def messages_part(shown, left_out)
        return nil if shown.empty?

        texts = shown.map { |message| message_text(message) }
        texts.insert(early_count, "[#{count(left_out, "message")} left out here]") if left_out.positive?
        ["What the user wrote so far, word for word, oldest first. A later message wins over an earlier one.", *texts].join("\n\n")
      end

      def message_text(message)
        from = "link #{message.from}" unless message.from == @facts.short_id || message.from.empty?
        mark = [MessageTime.date_clock(message.at), from].compact.join(", ")
        "[#{mark.empty? ? "user" : mark}] #{message.text}"
      end

      def others_part
        others = @facts.others
        return nil unless others.positive?

        "#{count(others, "message")} from others (agents, schedules, other sessions, invited people) #{others == 1 ? "is" : "are"} not copied."
      end

      def recap_part(text, room:)
        return NO_RECAP if text.nil?

        behind = @facts.turns_after_recap
        as_of = MessageTime.date_clock(@facts.recap[:created_at])
        age = [("as of #{as_of}" if as_of), ("written before its last #{count(behind, "turn")}" if behind.positive?)].compact
        head = "Its recap#{", #{age.join(", ")}" unless age.empty?}:\n"
        text = "#{text[0, RECAP_CHARS - 1]}…" if text.length > RECAP_CHARS
        room -= head.bytesize
        return "Its recap is left out: no room." if room < RECAP_MIN_BYTES / 2 && text.bytesize > room

        "#{head}#{self.class.keep_start(text, room)}"
      end

      # ── Words ──────────────────────────────────────────────────────────

      def clean(text) = Redact.text(text.to_s.dup.force_encoding(Encoding::UTF_8).scrub, VIEWER)
      def one_line(text) = text.to_s.scrub.gsub(/\s+/, " ").strip
      def count(number, noun) = "#{number} #{noun}#{"s" unless number == 1}"
      def short(text, chars) = text.length > chars ? "#{text[0, chars - 1]}…" : text

      # A path, on one line; a very long one keeps its end.
      def line(path, keep: :start)
        text = clean(one_line(path))
        return text if text.length <= LINE_CHARS

        keep == :end ? "…#{text[(1 - LINE_CHARS)..]}" : short(text, LINE_CHARS)
      end

      # +text+'s start, with a line saying how much is missing.
      def cut_start(text, chars:, bytes:)
        return text if text.length <= chars && text.bytesize <= bytes

        mark = "\n[… %d more characters left out]"
        room = [bytes - mark.bytesize - 8, 0].max
        kept = text[0, chars].byteslice(0, room).scrub("")
        "#{kept}#{format(mark, text.length - kept.length)}"
      end
    end
  end
end
