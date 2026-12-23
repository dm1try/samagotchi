# frozen_string_literal: true

require "json"
require "time"
require_relative "answer_tail"
require_relative "answer_text"
require_relative "bridge/card_store"
require_relative "client_id"
require_relative "llm_context_side"
require_relative "paths"
require_relative "redact"
require_relative "session"
require_relative "session_messages"
require_relative "session_stats"
require_relative "speaker"

module Samagotchi
  # What the owner wrote after an answer: the end of the answer and the start
  # of the next message, for each turn the owner opened in the last days (a
  # page's `runtime.follow_ups`, docs/pages.md). Text from the sessions, like
  # TurnExcerpts. Read-only, without a lock.
  #
  # Which sessions: SessionStats.window's (its project pick, its cap, no
  # test_run or scratch session), without the reflect sessions. The window
  # starts at a midnight, so two reads on one day start at the same place.
  #
  # Whose message: only the owner's own words (.owner?): never a schedule's,
  # a delegate's, an agent's, a plugin's, another person's or chi's. An
  # answer counts only when it stands between the turn's opening and the one
  # before it, as the model may still read it (LLMContextView.side).
  #
  # Every text loses its control characters, goes through Redact.text and
  # is cut after that, never before: a cut key would no longer look like one.
  module FollowUps
    DAYS = 7
    # Characters kept: of the answer its end, of the message its start, of
    # each quoted block ("> …") in the message its start.
    ANSWER_CHARS = 650
    MESSAGE_CHARS = 450
    QUOTE_CHARS = 120
    # A session one of whose turns was opened with this is a reflect session
    # (the reflect bundle's skills): its answers quote other sessions.
    REFLECT = /\bskill_reflect/
    # Terminal controls and the marks that reorder text on screen.
    CONTROLS = /[\u0000-\u0009\u000b-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/

    # One pair. +project+ is the session's project folder as shown (~ for the
    # home), nil for none; +at+ the message's time (ISO 8601); +via_send+
    # that it came through `chi send`, so a script may have sent it.
    Pair = Data.define(:session_id, :project, :at, :answer, :message, :via_send)

    # What the window holds besides the pairs: +continued+ first messages of
    # a continued session (their answer is in the session before),
    # +unanswered+ messages after a turn that left no answer, +card_texts+
    # texts typed on a question's card (at least: a session's cards.json keeps its last
    # ones), +reflect_sessions+ sessions skipped whole.
    LeftOut = Data.define(:continued, :unanswered, :card_texts, :reflect_sessions)

    # +pairs+ oldest first; +project+, +picked_by+, +days+, +since+,
    # +sessions_capped+ and +unreadable+ as SessionStats::Listing has them.
    Result = Data.define(:pairs, :left_out, :project, :picked_by, :days, :since, :sessions_capped, :unreadable)

    module_function

    # @param project [String, :all, nil] as SessionStats.window takes it
    # @param days [Integer] whole days before today, which is read too;
    #   the retention may give fewer (Result#days)
    # @return [Result]
    # @raise [ArgumentError] days SessionStats.window refuses
    def read(project: nil, days: DAYS, now: Time.now)
      window = SessionStats.window(project: project, days: days, now: midnight(now))
      since = Time.iso8601(window.since)
      counts = Hash.new(0)
      seen = {}
      # The oldest session first: a fork's copy of a turn comes after it.
      pairs = window.summaries.sort_by { |s| [s.created_at.to_s, s.id] }.flat_map do |summary|
        session_pairs(summary, window.roots[summary.id], since, seen, counts)
      end
      Result.new(pairs: pairs.sort_by { |pair| [Time.iso8601(pair.at), pair.session_id] }.freeze,
                 left_out: LeftOut.new(**LeftOut.members.to_h { |key| [key, counts[key]] }),
                 project: window.project, picked_by: window.picked_by, days: window.days, since: window.since,
                 sessions_capped: window.capped, unreadable: window.unreadable + counts[:unreadable])
    end

    def midnight(now) = now.getlocal.then { |t| Time.new(t.year, t.month, t.day) }

    def session_pairs(summary, root, since, seen, counts)
      raw = SessionStats.hashes(SessionMessages.read(Session.session_file(summary.id)))
      messages = LLMContextView.side(SessionMessages.restore(raw))
      openings = messages.select { |message| Speaker.turn_opening?(message) }
      if openings.any? { |message| REFLECT.match?(LLMContextView.user_text(message)) }
        counts[:reflect_sessions] += 1
        return []
      end

      counts[:card_texts] += card_texts(summary.id, since)
      answer = nil
      pairs = []
      messages.each do |message|
        unless Speaker.turn_opening?(message)
          answer = message if AnswerTail.answer?(message) && Array(message[:tool_calls]).empty?
          next
        end
        said = answer ? AnswerText.visible(answer[:content]) : ""
        answer = nil
        next unless follow_up?(message, summary, since) && fresh?(message, seen)

        # A new session's first message follows nothing: not counted.
        if !said.empty? then pairs << pair(message, said, summary.id, root)
        elsif !message.equal?(openings.first) then counts[:unanswered] += 1
        elsif !summary.continues.to_s.empty? then counts[:continued] += 1
        end
      end
      pairs
    rescue JSON::ParserError, SystemCallError
      counts[:unreadable] += 1
      []
    end

    def pair(message, said, session_id, root)
      Pair.new(session_id: session_id, project: root && Paths.tilde(root), at: message[:at], answer: end_of(said),
               message: start_of(LLMContextView.user_text(message)), via_send: message[:client_id] == ClientId::CLI_SEND)
    end

    # A turn the owner opened in the window, with some text of theirs.
    def follow_up?(message, summary, since)
      at = SessionStats.time(message[:at])
      at && at >= since && owner?(message, summary) && !LLMContextView.user_text(message).strip.empty?
    end

    # The owner's own words. Speaker.of alone reads a schedule's, a
    # delegate's and a plugin's opening as the owner's; the sender's id says
    # who it was. An opening with no id (an older chi's) is the owner's in a
    # session a person started. Not theirs either: the page's Restart, and a
    # Verify turn's text, which its button wrote.
    def owner?(message, summary)
      return false if Speaker.of(message) != :owner || message[:verify] || message[:client_id] == ClientId::WEB_RESTART

      id = message[:client_id]
      id.nil? ? SessionStats.person_started?(summary) : ClientId.owner?(id)
    end

    # Whether this turn wasn't met yet: a plugin's fork copies the
    # conversation, turn ids too.
    def fresh?(message, seen)
      key = message[:turn_id] || [message[:at], message[:content]]
      seen.key?(key) ? false : seen[key] = true
    end

    # How many of the session's question cards the owner typed a text on, in
    # the window (the text itself is not kept).
    def card_texts(id, since)
      path = File.join(Session.session_dir(id), Bridge::CardStore::FILE)
      return 0 unless File.exist?(path)

      data = JSON.parse(File.read(path).force_encoding(Encoding::UTF_8))
      SessionStats.hashes(data.is_a?(Hash) ? data["entries"] : nil).count do |entry|
        question = entry["pending_question"]
        answer = entry["answer"]
        next false unless question.is_a?(Hash) && answer.is_a?(Hash) && answer["by"].nil?

        at = SessionStats.time(question["created_at"])
        at && at >= since && !answer["freeform"].to_s.strip.empty?
      end
    end

    # +text+ on plain lines, with no empty ones, no controls, redacted.
    def clean(text)
      text = text.to_s.scrub.gsub(/\r\n?|[\u0085\u2028\u2029]/, "\n").tr("\t", " ").gsub(CONTROLS, "")
      Redact.text(text, Redact::Viewer.new(cwd: nil)).gsub(/\n\s*\n/, "\n").strip
    end

    def end_of(text)
      text = clean(text)
      return text if text.size <= ANSWER_CHARS

      "#{cut_mark(text.size - ANSWER_CHARS)}\n#{text[-ANSWER_CHARS..]}"
    end

    def start_of(text)
      text = clean(text).gsub(/(?:^>.*(?:\n|\z))+/) do |quote|
        quote.size > QUOTE_CHARS ? "#{quote[0, QUOTE_CHARS].rstrip} #{cut_mark(quote.size - QUOTE_CHARS)}\n" : quote
      end
      return text.chomp if text.size <= MESSAGE_CHARS

      "#{text[0, MESSAGE_CHARS]}\n#{cut_mark(text.size - MESSAGE_CHARS)}"
    end

    def cut_mark(count) = "[… #{count} characters cut]"
  end
end
