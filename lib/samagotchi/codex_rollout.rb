# frozen_string_literal: true

require "json"

module Samagotchi
  # Whether a Codex SessionStart hook comes from a fresh interactive Codex
  # (the TUI's first message), read from the first line of its rollout file
  # (the hook's `transcript_path`, `type: session_meta`). codex-peer's start
  # hook (`chi peer announce codex`) takes a waiting mark only then, never
  # for a `codex exec`, an `exec resume` or a subagent. The rule is an
  # allowlist: `payload.originator == "codex-tui"`, `payload.thread_source
  # == "user"`, a string `payload.source`, `payload.id` the hook's
  # session_id; anything else, missing or unreadable: no.
  #
  # The format is Codex's own, undocumented: checked on Codex 0.172.0.
  # Line 1 is big (about 19 KB: `payload.base_instructions`), so it is read
  # to the first newline within LINE_MAX_BYTES; the hook fires a second or
  # so after the file is born, so a missing file, a 0-byte one or a line
  # with no newline yet is tried again (TRIES × TRY_SECONDS), then given up.
  # The file must be a regular file (no link followed) whose real path is
  # under <codex home>/sessions. See docs/internals/peers.md.
  module CodexRollout
    CHECKED_ON = "Codex 0.172.0"
    LINE_MAX_BYTES = 1_048_576
    TRIES = 10
    TRY_SECONDS = 0.1
    ORIGINATOR = "codex-tui"
    THREAD_SOURCE = "user"

    module_function

    # @param path [String] the hook's transcript_path
    # @param session [String] the hook's session_id
    # @param codex_home [String] CODEX_HOME, else ~/.codex
    # @param sleeper [#call] waits between tries (specs: no real sleep)
    # @return [Boolean]
    def interactive_start?(path, session:, codex_home:, sleeper: ->(seconds) { sleep(seconds) })
      return false unless path.is_a?(String) && path.start_with?("/") && session.is_a?(String) && !session.empty?

      line = nil
      TRIES.times do |try|
        line = first_line(path, codex_home)
        break unless line == :again

        sleeper.call(TRY_SECONDS) if try < TRIES - 1
      end
      line.is_a?(String) && interactive_meta?(line, session)
    end

    # Line 1 of +path+ (newline-terminated), :again (not there yet, empty or
    # still being written), or nil (never: a link, not a file, outside the
    # sessions folder, unreadable, over LINE_MAX_BYTES).
    def first_line(path, codex_home)
      stat = File.lstat(path)
      return nil unless stat.file? && under?(path, codex_home)

      # NONBLOCK and the open file's own stat: a FIFO (or anything but a
      # regular file) swapped in after the lstat can't block the hook.
      line = File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |io|
        next :not_file unless io.stat.file?

        io.binmode
        io.gets("\n", LINE_MAX_BYTES + 1)
      end
      return nil if line == :not_file
      return :again if line.nil?
      return line if line.end_with?("\n")

      line.bytesize > LINE_MAX_BYTES ? nil : :again
    rescue Errno::ENOENT
      :again
    rescue SystemCallError, IOError
      nil
    end

    # +path+'s real path is under <codex_home>/sessions.
    def under?(path, codex_home)
      root = File.realpath(File.join(codex_home.to_s, "sessions"))
      File.realpath(path).start_with?("#{root}/")
    rescue SystemCallError, ArgumentError
      false
    end

    def interactive_meta?(line, session)
      data = JSON.parse(line.dup.force_encoding(Encoding::UTF_8))
      payload = data.is_a?(Hash) && data["type"] == "session_meta" ? data["payload"] : nil
      payload.is_a?(Hash) && payload["id"] == session && payload["originator"] == ORIGINATOR &&
        payload["thread_source"] == THREAD_SOURCE && payload["source"].is_a?(String)
    rescue JSON::ParserError, EncodingError
      false
    end
  end
end
