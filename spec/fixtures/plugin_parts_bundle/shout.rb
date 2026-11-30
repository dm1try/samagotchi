# frozen_string_literal: true

# The second part (spec fixture): its class body needs helpers.rb's Talker.
class Plugin
  class Shout < Talker
    def say(text) = super.upcase
  end
end
