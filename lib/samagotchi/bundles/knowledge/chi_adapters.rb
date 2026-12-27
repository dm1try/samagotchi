# frozen_string_literal: true

# The knowledge bundle's chi-data adapters (manifest.yml plugin: parts:),
# the opt-in sources `knowledge_add kind: chi` adds (docs/bundles.md):
#   SessionsAdapter  this project's saved sessions (ctx.sessions.list, read):
#                    one item per session, the owner's and the model's text
#                    only (ctx.speaker: no participant's turn, tool output,
#                    thinking or notes), chunked by message so a
#                    hit points at its message (s:<id>#<message>, read with
#                    knowledge_search open:). Incremental: only the sessions
#                    written since the last listing are read; a deleted or
#                    pruned session's rows go (#gone, ctx.sessions.present_ids).
#                    Its text and titles go through ctx.redact first: a key
#                    pasted in a prompt or quoted in an answer is never
#                    indexed. An error there fails the refresh, with
#                    nothing of that session stored.
#   ContextAdapter   the latest texts of this project's attached context
#                    (ctx.context.snapshots): one item per source, its
#                    revision the sig. Pointer c:<key>#<line>.
require "time"

class Plugin
  class SessionsAdapter
    # A session written within this many seconds before the last listing
    # began is listed again (mtimes are whole seconds).
    SLACK = 2
    # What a hit's chunk says a message was, by its ctx.speaker.
    SPEAKERS = { owner: "you", model: "model" }.freeze
    # The owner's own lines: a prompt (no kind) or a mid-turn line.
    USER_KINDS = [nil, "input"].freeze
    # The rule an item was indexed by, its sig's prefix ("2:<updated_at>"):
    # an index with a sig of another rule lists its sessions in full again
    # (Plugin#adapter_for), so a session indexed before a participant's
    # turns were dropped is read again.
    RULE = "2"

    # @param sessions [#list, #present_ids, #read] ctx.sessions
    # @param listed_at [Integer, nil] when the last listing began (epoch)
    # @param speaker [#call] who wrote a message (ctx.speaker)
    # @param redact [#call] a text without its secrets (ctx.redact)
    def initialize(sessions, speaker:, redact:, listed_at: nil)
      @sessions = sessions
      @speaker = speaker
      @redact = redact
      @since = listed_at && Time.at(listed_at.to_i - SLACK)
    end

    def skipped = {}

    # The sessions written since the last listing (all of them the first time).
    # @return [Array<Item>]
    def items
      @present = @sessions.present_ids
      @sessions.list(changed_since: @since).filter_map do |row|
        updated = epoch(row[:updated_at]) or next
        title = @redact.call(row[:title].to_s).gsub(/\s+/, " ").strip[0, 80]
        Item.new(key: row[:id], sig: "#{RULE}:#{row[:updated_at]}", title: "session #{title.empty? ? row[:id][0, 8] : title}",
                 ptr: "s:#{row[:id]}", url: nil, path: nil, updated_at: updated)
      end
    end

    # The old keys of sessions no longer saved.
    def gone(old_keys) = old_keys - (@present || @sessions.present_ids)

    def text(_item) = nil

    # Whether +sig+ was indexed by this RULE.
    def self.current?(sig) = sig.to_s.start_with?("#{RULE}:")

    # The session's owner and model messages, as chunks of at most
    # Chunker::MAX chars, each one's line the index of the message it
    # starts at (ctx.sessions.read's messages); nil when it can't be read.
    # A participant's turn goes whole, from its opening to the next one:
    # their lines, the model's answers and any line merged into it.
    def chunks(item)
      messages = @sessions.read(item.key)[:messages]
      out = []
      body = +""
      start = nil
      participant = false
      flush = lambda do
        out << { title: item.title, body: body.strip, line: start } unless body.strip.empty?
        body = +""
      end
      Array(messages).each_with_index do |message, index|
        next unless message.is_a?(Hash)

        speaker = @speaker.call(message)
        participant = speaker == :participant if opening?(message)
        next if participant

        said = said(message, speaker) or next

        Chunker.pieces("#{SPEAKERS.fetch(speaker)}: #{said}\n\n").each do |piece|
          flush.call if body.length + piece.length > Chunker::MAX
          start = index if body.empty?
          body << piece
        end
      end
      flush.call
      out
    rescue Samagotchi::Plugin::Sessions::Error
      nil
    end

    private

    # A session's updated_at in seconds; nil when it isn't a time (the
    # session is left out). Only this is rescued: an ArgumentError of
    # ctx.redact must fail the refresh, not leave a session out unseen.
    def epoch(value)
      Time.iso8601(value.to_s).to_i
    rescue ArgumentError
      nil
    end

    # The owner's prompt or mid-turn line, or the model's answer: its text.
    def said(message, speaker)
      kind = message[:kind]&.to_s
      keep = (speaker == :owner && USER_KINDS.include?(kind)) || (speaker == :model && kind.nil?)
      return nil unless keep

      text = message[:content]
      return nil unless text.is_a?(String) && !text.strip.empty?

      Chunker.clean(text)&.then { |clean| @redact.call(clean).strip }
    end

    # A turn's first message: one with a turn_id (a prompt, anyone's) or a
    # turn_start one (a wake turn's note or report). Not a kind-less user
    # line without either: a running turn's merged input in a live snapshot
    # (Bridge::TurnAccumulator) has no kind, and a `!cmd` line runs no
    # turn; a participant's turn then runs on over it (dropping more, never
    # less).
    def opening?(message)
      message[:turn_start] == true || !message[:turn_id].nil?
    end
  end

  class ContextAdapter
    # @param context [#snapshots] ctx.context
    def initialize(context)
      @context = context
      @texts = {}
    end

    def skipped = {}

    # @return [Array<Item>] one per source with a text
    def items
      @context.snapshots.filter_map do |row|
        key = ContextAdapter.key(row)
        @texts[key] = row[:text]
        own = row[:session_id] ? " (session #{row[:session_id][0, 8]})" : ""
        hint = row[:hint].to_s
        Item.new(key: key, sig: row[:revision].to_s, title: "context #{row[:name]}#{own}", ptr: "c:#{key}",
                 url: hint.match?(%r{\Ahttps?://}) ? hint : nil, path: nil, updated_at: epoch(row[:fetched_at]))
      end
    end

    def text(item) = Chunker.clean(@texts[item.key])

    # project/<name>, or session:<id>/<name> for a session's own source.
    def self.key(row) = row[:session_id] ? "session:#{row[:session_id]}/#{row[:name]}" : "project/#{row[:name]}"

    # [scope, session id, name] of a key (#key's).
    def self.parse(key)
      case key
      when %r{\Aproject/([^/]+)\z} then ["project", nil, Regexp.last_match(1)]
      when %r{\Asession:([^/]+)/([^/]+)\z} then ["session", Regexp.last_match(1), Regexp.last_match(2)]
      end
    end

    private

    def epoch(value)
      value ? Time.iso8601(value.to_s).to_i : nil
    rescue ArgumentError
      nil
    end
  end
end
