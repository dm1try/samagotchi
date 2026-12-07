# frozen_string_literal: true

require "json"
require "fileutils"
require "time"
require_relative "atomic_file"
require_relative "degrade"

module Samagotchi
  # A participant's view of a session on disk (docs/internals/audiences.md,
  # The participant audience): their audience's finished turns as its fold
  # last held them, one copy per grant, in the session's folder
  # (<session dir>/view/participant-<grant id>/view.json), removed with the
  # session. The worker writes it whole after each backfill and each settle
  # (ParticipantAudience's +persist+); chi web reads it when no worker
  # serves them a live view (Web::ParticipantShow). Holds only what the
  # audience's gate let through (projected, redacted). No plugin, no Web.
  module ParticipantViewStore
    DIR = "view"
    FILE = "view.json"
    VERSION = 1
    # A grant id (Grants::ID_RE, not required here: it brings Grants).
    GRANT_ID_RE = /\Ap_[0-9a-f]{8}\z/

    # What a read gives: the finished turns' items, their drawings
    # ({turn_id => {events:, end:}}: ParticipantDrawings, as the audience's
    # snapshot has them) and when the worker wrote it (an ISO 8601 String).
    View = Data.define(:items, :drawings, :written_at)

    module_function

    # @return [String, nil] the grant's view folder; nil for a grant id of
    #   another shape (never a path from it)
    def dir(session_dir, grant_id)
      return nil unless session_dir && GRANT_ID_RE.match?(grant_id.to_s)

      File.join(session_dir.to_s, DIR, "participant-#{grant_id}")
    end

    # @return [String, nil] its view.json
    def path(session_dir, grant_id)
      folder = dir(session_dir, grant_id) or return nil
      File.join(folder, FILE)
    end

    # Write the view whole (AtomicFile, 0600, its folder 0700). Raises on
    # failure (the caller logs it once): a reader keeps the previous file.
    # Nothing (nil) once the session's folder is gone: a write still in
    # flight as the session is deleted never makes it again.
    # @raise [ArgumentError] a grant id of another shape
    def write(session_dir, grant_id, items:, drawings: {})
      folder = dir(session_dir, grant_id) or raise ArgumentError, "grant id #{grant_id.inspect}"
      return nil unless File.directory?(session_dir.to_s)

      FileUtils.mkdir_p(folder, mode: 0o700)
      body = JSON.generate({ v: VERSION, written_at: Time.now.utc.iso8601(3), items: items, drawings: drawings })
      AtomicFile.write(File.join(folder, FILE), body, perm: 0o600)
    end

    # @return [View, nil] nil when there is none, or it doesn't read as this
    #   version's shape (one degrade line)
    def read(session_dir, grant_id)
      file = path(session_dir, grant_id) or return nil
      return nil unless File.file?(file)

      Degrade.call(:web, "participant_view_unreadable", fallback: nil, rescue: [SystemCallError, JSON::ParserError, TypeError]) do
        data = JSON.parse(File.read(file).force_encoding(Encoding::UTF_8))
        raise TypeError, "view v#{data["v"].inspect if data.is_a?(Hash)}" unless shaped?(data)

        View.new(items: data["items"], drawings: data["drawings"] || {}, written_at: data["written_at"])
      end
    end

    def shaped?(data)
      data.is_a?(Hash) && data["v"] == VERSION && data["items"].is_a?(Array) && data["items"].all?(Hash) &&
        (data["drawings"].nil? || data["drawings"].is_a?(Hash))
    end
  end
end
