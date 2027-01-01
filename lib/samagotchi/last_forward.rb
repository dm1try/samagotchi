# frozen_string_literal: true

require "fileutils"
require "json"
require "time"
require_relative "atomic_file"
require_relative "log"
require_relative "session"

module Samagotchi
  # The last message a session forwarded (Tools::Forward), kept as one entry
  # in FILE beside the sessions folder: chi web's `last` (Web::LastAsk) goes
  # on in the session it went to. One for all sessions: a newer forward of
  # another session takes its place. Written in a worker, so it loads no chi
  # web file.
  module LastForward
    module_function

    FILE = "last_forward.json"

    # +from+ and +to+: whole session ids; +at+: Time.
    Entry = Data.define(:from, :to, :at)

    def path(state_dir:) = File.join(File.dirname(File.expand_path(state_dir)), FILE)

    # Never raises: a write that can't happen is logged, and the forward
    # still counts as sent.
    def record(from:, to:, state_dir:, at: Time.now)
      file = path(state_dir: state_dir)
      FileUtils.mkdir_p(File.dirname(file))
      AtomicFile.write(file, JSON.generate({ "from" => from, "to" => to, "at" => at.utc.iso8601(3) }), perm: 0o600)
    rescue StandardError => e
      Log.warn(:turn, "last_forward_write_failed", from: from, to: to, msg: "#{e.class}: #{e.message}")
    end

    # @return [Entry, nil] nil when there is none, or the file is unreadable
    #   or not one
    def read(state_dir:)
      data = JSON.parse(File.read(path(state_dir: state_dir)))
      return nil unless data.is_a?(Hash) && Session.valid_id?(data["from"]) && Session.valid_id?(data["to"])

      Entry.new(from: data["from"], to: data["to"], at: Time.iso8601(data["at"].to_s))
    rescue SystemCallError, IOError, JSON::ParserError, ArgumentError
      nil
    end
  end
end
