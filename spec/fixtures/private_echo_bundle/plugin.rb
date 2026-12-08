# frozen_string_literal: true

require "securerandom"

# The private command road's test bundle (docs/plugins.md, Commands:
# private: and params:): /pecho answers with the typed name and a link
# made in the handler (so it exists only in the answer), /psleep sleeps,
# and /pubecho is a public control.
class Plugin
  PECHO = { name: { required: true, rest: true, max: 64 }, cap: { type: "number" } }.freeze
  PSLEEP = { seconds: { type: "number", required: true } }.freeze

  def register(chi)
    chi.command "/pecho", "answer with the name and a fresh link, only to the asker", private: true, params: PECHO do |values, _ctx|
      "pecho answer: #{values["name"]} cap=#{values["cap"].inspect} link=chp_#{SecureRandom.hex(12)}"
    end
    chi.command "/psleep", "sleep N seconds, then answer", private: true, params: PSLEEP do |values, _ctx|
      sleep values["seconds"] # sleep-ok: the slowness is the behaviour under test
      "psleep done after #{values["seconds"]}s"
    end
    chi.command "/pubecho", "public control: answer with the words", anytime: true do |args, _ctx|
      "pubecho answer: #{args}"
    end
  end
end
