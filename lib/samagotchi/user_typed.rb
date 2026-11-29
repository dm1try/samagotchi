# frozen_string_literal: true

module Samagotchi
  # Whether the plugin command running on this thread was typed by a person
  # at a UI: the web (a card's button keeps its tab's id) or an attached
  # TUI, never `chi send` (the model's own shell can run it), a tool call,
  # a delegate or a participant (ClientId interactive: false). What acts as
  # the user on their screen, or writes another agent's settings, runs only
  # then (claude-peer's Show and Add the start hook). Set by
  # SessionCommands#run_bundle_command from CommandQueue's user_ui?, read
  # by ctx.user_typed?. Like CacheConfirm.asking: per thread, nested, and a
  # thread the command starts doesn't inherit it.
  module UserTyped
    KEY = :samagotchi_user_typed

    module_function

    # Run +block+ with +flag+ as this thread's answer.
    def as(flag)
      previous = Thread.current[KEY]
      Thread.current[KEY] = flag ? true : false
      yield
    ensure
      Thread.current[KEY] = previous
    end

    def typed? = Thread.current[KEY] == true
  end
end
