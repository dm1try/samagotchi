# frozen_string_literal: true

# The compatibility corpus's now.json (ReleaseTools.write_compat_corpus!):
# the compat session's done line, by its one writer (Bridge::NowLine), its
# times pinned; spec/compat/readers_spec.rb reads it back as chi web's
# session summary does.
module CompatNowLine
  STAMP = "2026-01-01T00:00:00Z"

  module_function

  # @return [String] the now.json written
  def write!(session_dir)
    require "time"
    require_relative "../../lib/samagotchi/bridge/now_line"
    line = Samagotchi::Bridge::NowLine.new(session_dir, last_turn: -> { Struct.new(:ended_at).new(STAMP) },
                                                        clock: -> { Time.iso8601(STAMP) })
    line.call({ type: :turn_completed, turn_id: "compat-now-turn", result: Struct.new(:text).new("Compatibility checked.") })
    File.join(session_dir, Samagotchi::Bridge::NowLine::FILE)
  end
end
