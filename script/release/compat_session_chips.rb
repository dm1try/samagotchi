# frozen_string_literal: true

require "json"

# The compatibility corpus's chips.json (ReleaseTools.write_compat_corpus!):
# a bundle's chip in the compat session's folder, by its one writer
# (SessionChips#update), its stamp pinned; spec/compat/readers_spec.rb reads it
# back as chi web's context route does.
module CompatSessionChips
  STAMP = "2026-01-01T00:00:00Z"

  module_function

  # @return [String] the chips.json written
  def write!(session_id, sessions_dir)
    require_relative "../../lib/samagotchi/session_chips"
    Samagotchi::SessionChips.new(session_id, state_dir: sessions_dir).update("compat") do |mine|
      mine.merge("cap" => { "label" => "cap · $1.20 of $5.00", "state" => "warn", "dot" => false, "title" => nil,
                            "at" => nil, "body" => "compatibility corpus",
                            "actions" => [{ "label" => "Raise", "command" => "/cap 10", "primary" => true }] })
    end
    path = Samagotchi::SessionChips.path(session_id, state_dir: sessions_dir)
    data = JSON.parse(File.read(path))
    data["compat"]["cap"]["set_at"] = STAMP
    File.write(path, "#{JSON.generate(data)}\n")
    path
  end
end
