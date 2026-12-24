# frozen_string_literal: true

require "uri"
require_relative "host_config"
require_relative "log"

module Samagotchi
  # The line a session on the native loop gets: that way of talking to
  # llama.cpp will be removed, and what to write in config.yml instead. Once
  # per session and host, as a turn starts, the way ThinkingNotices' lines
  # are said.
  #
  # Turn thread only: no lock.
  class NativeLoopNotice
    # The notice's label (config> …): what the user changes.
    HOOK = "config"

    # @param session [#call] → Session, nil (its id: once per session)
    # @param notify  [#call] (text, level, source) → a notice
    def initialize(session:, notify:)
      @session = session
      @notify = notify
      @said = Set.new
    end

    # A turn starts on +target+ (HostRegistry::ModelTarget).
    def turn_started(target)
      entry = target.entry
      return if entry.chat? || !@said.add?([@session.call&.id, entry.name])

      @notify.call("a later release removes chi's old way to talk to llama.cpp, which this session uses: " \
                   "#{advice(entry)} in config.yml, then restart the session", :warn, HOOK)
    rescue StandardError => e
      Log.warn(:model, "native_loop_notice_failed", error: e.class.name, msg: e.message.to_s[0, 200])
    end

    private

    # What to write. The `default` host made from server: has no hosts:
    # entry, so it gets a whole one.
    def advice(entry)
      fields = settings(entry)
      return "set #{fields.map { |key, value| "#{key}: #{value}" }.join(", ")} under hosts.#{entry.name}" if HostConfig.written?(entry.name)

      whole = { host: entry.host, port: entry.port, **fields }
      "add #{entry.name}: {#{whole.map { |key, value| "#{key}: #{value}" }.join(", ")}} under hosts:"
    end

    # api: openai; a url: with its /v1 (the native loop ignores a path, the
    # chat API's base needs it); control_tokens: escape on a host that
    # counts as remote, which chi doesn't ask whether it is a llama.cpp.
    def settings(entry)
      fields = { api: "openai" }
      fields[:url] = "#{entry.url[%r{\A[a-z]+://[^/?#]+}i]}/v1" if entry.url && !entry.url.match?(%r{/v1/?\z})
      fields[:control_tokens] = "escape" if entry.remote? && entry.control_tokens.nil?
      fields
    end
  end
end
