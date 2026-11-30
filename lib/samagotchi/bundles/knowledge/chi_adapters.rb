# frozen_string_literal: true

# The knowledge bundle's chi-data adapters (manifest.yml plugin: parts:),
# the opt-in sources `knowledge_add kind: chi` adds (docs/bundles.md):
#   SessionsAdapter  this project's saved sessions (ctx.sessions.list, read):
#                    one item per session, its user and model text only (no
#                    tool output, thinking or notes), chunked by message so a
#                    hit points at its message (s:<id>#<message>, read with
#                    knowledge_search open:). Incremental: only the sessions
#                    written since the last listing are read; a deleted or
#                    pruned session's rows go (#gone, ctx.sessions.present_ids).
#                    Its text and titles go through Redact.text first, as
#                    TurnExcerpts' do: a key pasted in a prompt or quoted in
#                    an answer is never indexed.
#   ContextAdapter   the latest texts of this project's attached context
#                    (ctx.context.snapshots): one item per source, its
#                    revision the sig. Pointer c:<key>#<line>.
require "time"
require "samagotchi/redact"

class Plugin
  class SessionsAdapter
    # A session written within this many seconds before the last listing
    # began is listed again (mtimes are whole seconds).
    SLACK = 2
    # What a hit's chunk says a message was.
    SPEAKERS = { "user" => "you", "model" => "model" }.freeze
    # The user's own lines: a prompt (no kind) or a mid-turn line.
    USER_KINDS = [nil, "input"].freeze
    # Secrets by shape and by name, the session's folder kept as it is.
    VIEWER = Samagotchi::Redact::Viewer.new(cwd: nil)

    # @param sessions [#list, #present_ids, #read] ctx.sessions
    # @param listed_at [Integer, nil] when the last listing began (epoch)
    def initialize(sessions, listed_at: nil)
      @sessions = sessions
      @since = listed_at && Time.at(listed_at.to_i - SLACK)
    end

    def skipped = {}

    # The sessions written since the last listing (all of them the first time).
    # @return [Array<Item>]
    def items
      @present = @sessions.present_ids
      @sessions.list(changed_since: @since).filter_map do |row|
        updated = Time.iso8601(row[:updated_at].to_s).to_i
        title = SessionsAdapter.redact(row[:title].to_s).gsub(/\s+/, " ").strip[0, 80]
        Item.new(key: row[:id], sig: row[:updated_at].to_s, title: "session #{title.empty? ? row[:id][0, 8] : title}",
                 ptr: "s:#{row[:id]}", url: nil, path: nil, updated_at: updated)
      rescue ArgumentError
        nil
      end
    end

    # The old keys of sessions no longer saved.
    def gone(old_keys) = old_keys - (@present || @sessions.present_ids)

    def text(_item) = nil

    # +text+ as valid UTF-8 with its secrets redacted.
    def self.redact(text) = Samagotchi::Redact.text(text.dup.force_encoding(Encoding::UTF_8).scrub(""), VIEWER)

    # The session's user and model messages, as chunks of at most
    # Chunker::MAX chars, each one's line the index of the message it
    # starts at (ctx.sessions.read's messages); nil when it can't be read.
    def chunks(item)
      messages = @sessions.read(item.key)[:messages]
      out = []
      body = +""
      start = nil
      flush = lambda do
        out << { title: item.title, body: body.strip, line: start } unless body.strip.empty?
        body = +""
      end
      Array(messages).each_with_index do |message, index|
        said = said(message) or next

        Chunker.pieces("#{SPEAKERS.fetch(message[:role].to_s)}: #{said}\n\n").each do |piece|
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

    def said(message)
      return nil unless message.is_a?(Hash)

      role = message[:role].to_s
      user = role == "user" && USER_KINDS.include?(message[:kind]&.to_s) && message[:source].nil? && !chi_line?(message)
      return nil unless user || (role == "model" && message[:kind].nil?)

      text = message[:content]
      return nil unless text.is_a?(String) && !text.strip.empty?

      Chunker.clean(text)&.then { |clean| SessionsAdapter.redact(clean).strip }
    end

    # A user message chi wrote, not the user: a `!cmd` line ("!(cmd)\n<its
    # output>", no turn_id: Steer.shell_line?'s shape, an env or a .env
    # it printed), or /continue no's reason line (an opening_id, no
    # turn_id: TurnFlow#abort_continue!, a template around the original
    # prompt and the interrupted tools' trace).
    def chi_line?(message)
      return false if message[:turn_id]

      message[:content].to_s.start_with?("!(") || message[:opening_id].is_a?(String)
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
