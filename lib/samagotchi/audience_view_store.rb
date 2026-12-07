# frozen_string_literal: true

require "json"
require "time"
require_relative "atomic_file"
require_relative "degrade"

module Samagotchi
  # An audience viewer's view of a session on disk (docs/internals/audiences.md,
  # The participant audience): their audience's finished turns as its fold
  # last held them, one copy per audience and viewer, in the session's
  # folder (<session dir>/view/<audience>-<viewer>/view.json; a
  # participant's is view/participant-<grant id>/), removed with the
  # session. The worker writes it whole after each backfill and each settle
  # (the registration's +persist+: ParticipantAudience's); chi web reads it
  # when no worker serves the viewer a live view (Web::ParticipantShow, by
  # the principal's audience). Holds only what the audience's gate let
  # through (projected, redacted). No plugin, no Web: chi web reads it with
  # no audience code loaded.
  module AudienceViewStore
    DIR = "view"
    FILE = "view.json"
    VERSION = 1
    # An audience's name (WorkerSidecar::AUDIENCE_NAME, not required here:
    # the sidecar brings more). No "-": it ends the folder's audience part.
    AUDIENCE_RE = /\A[a-z][a-z0-9_]*\z/
    # A viewer key (a participant's grant id, Grants::ID_RE, passes): one
    # path segment of lowercase letters, digits and "_", never "-", "." or
    # "/".
    VIEWER_RE = /\A[a-z0-9][a-z0-9_]{0,63}\z/

    # What a read gives: the finished turns' items, their drawings
    # ({turn_id => {events:, end:}}: ParticipantDrawings, as the audience's
    # snapshot has them) and when the worker wrote it (an ISO 8601 String).
    View = Data.define(:items, :drawings, :written_at)

    module_function

    # @return [String, nil] the viewer's view folder in +audience+; nil for
    #   a name or key of another shape (never a path from it)
    def dir(session_dir, audience, viewer)
      return nil unless session_dir && AUDIENCE_RE.match?(audience.to_s) && VIEWER_RE.match?(viewer.to_s)

      File.join(session_dir.to_s, DIR, "#{audience}-#{viewer}")
    end

    # @return [String, nil] its view.json
    def path(session_dir, audience, viewer)
      folder = dir(session_dir, audience, viewer) or return nil
      File.join(folder, FILE)
    end

    # Write the view whole (AtomicFile, 0600, its folder 0700). Raises on
    # failure (the caller logs it once): a reader keeps the previous file.
    # Nothing (nil) once the session's folder is gone: a write still in
    # flight as the session is deleted never makes it again.
    # @raise [ArgumentError] a name or key of another shape
    def write(session_dir, audience, viewer, items:, drawings: {})
      folder = dir(session_dir, audience, viewer) or raise ArgumentError, "audience view #{audience.inspect} #{viewer.inspect}"
      # Each folder under the session's own, never the session's itself
      # (mkdir_p would make it again after a delete).
      [File.dirname(folder), folder].each do |path|
        Dir.mkdir(path, 0o700)
      rescue Errno::EEXIST
        nil
      rescue Errno::ENOENT
        return nil
      end
      body = JSON.generate({ v: VERSION, written_at: Time.now.utc.iso8601(3), items: items, drawings: drawings })
      AtomicFile.write(File.join(folder, FILE), body, perm: 0o600)
    end

    # @return [View, nil] nil when there is none, or it doesn't read as this
    #   version's shape (one degrade line)
    def read(session_dir, audience, viewer)
      file = path(session_dir, audience, viewer) or return nil
      return nil unless File.file?(file)

      Degrade.call(:web, "audience_view_unreadable", fallback: nil, rescue: [SystemCallError, JSON::ParserError, TypeError]) do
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
