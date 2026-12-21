# frozen_string_literal: true

require "json"
require_relative "atomic_file"
require_relative "log"
require_relative "session"
require_relative "spawn_notice_result"

module Samagotchi
  # Create-scoped retry metadata for Web::AskCreate. It is written before the
  # worker starts and read by later request_id retries; it is deliberately not
  # reconstructed from cards.json or carried into a Continue.
  module CreateNoticeResult
    FILE = "create_notice_result.json"

    module_function

    def path(session_id, state_dir:)
      File.join(Session.session_dir(session_id, state_dir: state_dir), FILE)
    end

    def write(session, state_dir:)
      payload = {
        "saved_lines" => session.notice_lines || [],
        "fallback_lines" => session.notice_fallback_lines || [],
        "model_warning" => session.model_warning
      }
      AtomicFile.write(path(session.id, state_dir: state_dir), JSON.generate(payload))
    end

    # A missing file is the legacy path for a session made by an older chi (or
    # after a metadata write failure). Never inspect later notices to rebuild it.
    def read(session_id, state_dir:)
      file = path(session_id, state_dir: state_dir)
      unless File.file?(file)
        Log.warn(:web, "create_notice_result_missing", sid: session_id)
        return SpawnNoticeResult.empty
      end

      data = JSON.parse(File.read(file))
      SpawnNoticeResult.from_h(data) || raise(JSON::ParserError, "invalid create notice result")
    rescue JSON::ParserError, SystemCallError, TypeError => e
      Log.warn(:web, "create_notice_result_unreadable", sid: session_id, error: e.class.name, msg: e.message)
      SpawnNoticeResult.empty
    end
  end
end
