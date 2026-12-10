# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "atomic_file"

require_relative "session"

module Samagotchi
  # The idle recap saved with its session, in <session dir>/recap.json:
  #   {text, title, covered, covered_digest, model, created_at}
  # (title: the auto title the recap reply led with, RecapTitle; absent in
  # a recap saved before it, or when no reply gave one).
  # A separate file, so it never races the session-file save at the end of a
  # turn. Follows the Engine's current session.
  class RecapStore
    FILE = "recap.json"
    # A session card's or the picker's recap line.
    PREVIEW_CHARS = 140
    # "The user was testing…" / "The user and the assistant were exploring…":
    # the recap prompt opens with the user's task this way, which spent ~30
    # of a card's visible characters on the same words every time. Only a
    # subject plus an -ing verb ("was testing") or a regular past tense
    # ("explored"); not one that names a wish or a request ("asked the
    # assistant to", "wanted"), which reads wrong without its subject.
    # Irregular past tenses ("ran", "made") keep their subject.
    NOT_STRIPPED = %w[asked wanted requested needed hoped preferred expected seemed].freeze
    SUBJECT_RE = /\AThe user(?: and (?:the )?assistant)? (?:(?:was|were|is|are) (?=[a-z]+ing\b)|(?=[a-z]+ed\b)(?!(?:#{NOT_STRIPPED.join("|")})\b))/

    # @param session_id_lookup [#call] the current session's id, or nil
    # @param state_dir_lookup [#call] the state dir holding the sessions
    def initialize(session_id_lookup:, state_dir_lookup:)
      @session_id_lookup = session_id_lookup
      @state_dir_lookup = state_dir_lookup
    end

    # @return [String, nil] the session the store reads and writes now
    def key
      @session_id_lookup.call
    end

    # @return [Hash, nil] the saved recap (symbol keys), nil when none
    def load
      id = key
      id && self.class.read(Session.session_dir(id, state_dir: @state_dir_lookup.call))
    end

    # Write +state+ atomically. Skipped when the session file is gone (deleted,
    # or discarded as empty), so this never recreates a removed session's dir.
    def save(state)
      id = key
      return unless id

      state_dir = @state_dir_lookup.call
      return unless File.exist?(File.join(state_dir, "#{id}.json"))

      dir = Session.session_dir(id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      path = File.join(dir, FILE)
      AtomicFile.write(path, JSON.generate(state))
    end

    # Remove the saved recap (it no longer describes the session).
    def delete
      id = key
      return unless id

      FileUtils.rm_f(File.join(Session.session_dir(id, state_dir: @state_dir_lookup.call), FILE))
    end

    # @return [Hash, nil] the recap saved in +session_dir+, nil when there is
    #   none or it can't be read
    def self.read(session_dir)
      data = JSON.parse(File.read(File.join(session_dir, FILE)).force_encoding(Encoding::UTF_8), symbolize_names: true)
      return nil unless data.is_a?(Hash) && !data[:text].to_s.strip.empty?

      data
    rescue StandardError
      nil
    end

    # What a session card or list row reads from the saved recap.
    # +preview+: #preview's sentence; +title+: the auto title, or nil.
    Card = Data.define(:preview, :title)

    # @return [Card] the saved recap's preview and auto title, from one
    #   read (both nil when there is no recap)
    def self.card(session_dir)
      data = read(session_dir)
      title = data&.dig(:title).to_s.gsub(/\s+/, " ").strip
      Card.new(preview: preview_of(data), title: title.empty? ? nil : title)
    end

    # @return [String, nil] the first sentence of the recap saved in
    #   +session_dir+, on one line, without the subject phrase (SUBJECT_RE)
    #   and cut to PREVIEW_CHARS. The full recap keeps its sentence.
    def self.preview(session_dir) = preview_of(read(session_dir))

    # #preview of a recap already read (RecapStore.read's hash, or nil).
    def self.preview_of(data)
      text = data&.dig(:text).to_s.gsub(/\s+/, " ").strip
      return nil if text.empty?

      first = text[/\A.*?[.!?](?=\s|\z)/] || text
      first = first.sub(SUBJECT_RE, "").sub(/\A[a-z]/, &:upcase)
      first.length > PREVIEW_CHARS ? "#{first[0, PREVIEW_CHARS - 1]}…" : first
    end
  end
end
