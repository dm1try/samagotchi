# frozen_string_literal: true

module Samagotchi
  # /continue [TASK], read as the chi terminal and chi web's page type it
  # (the page's twin: web/public/continue_line.js): the session goes on in a
  # new one (SessionContinue, as the page's continue →), and TASK is that
  # one's first message. A UI's own command: the continue stops the session's
  # worker, so no worker runs it, and a message that says /continue (chi
  # send, a schedule, another session, someone invited) never continues.
  #
  # The one thing it could be mistaken for is the step limit's answer, which
  # was /continue until 0.230 and is /more now (TurnFlow): a bare yes or no is
  # never a TASK (.answer?), and a continue refused because that question
  # waits says the same line (STEP_LIMIT).
  module ContinueLine
    NAME = "/continue"

    # What a UI says to /continue yes or no, and to any /continue while the
    # step-limit question waits.
    STEP_LIMIT = "the step limit is answered with /more (goes on here) or /more no (stops); " \
                 "after that, #{NAME} TASK starts a new session with TASK".freeze

    # What everyone else gets: a message, a command sent to the worker, an
    # older chi's page or terminal (SessionCommands#renamed_continue).
    NOT_HERE = "#{NAME} continues a session in a new one, and only its owner can type it, in chi's page or a chi terminal " \
               "(reload or reopen one from before this chi); the step limit is answered with /more".freeze

    LINE = /\A#{Regexp.escape(NAME)}(?:\s+(.*))?\z/m
    private_constant :LINE

    # @return [String, nil] the TASK, as typed ("" for the bare word); nil
    #   when +line+ isn't a /continue
    def self.task(line)
      match = LINE.match(line.to_s.strip)
      match && match[1].to_s
    end

    # Whether +task+ is only an answer to the step limit.
    def self.answer?(task) = task.to_s.match?(/\A(?:yes|y|no|n)\z/i)
  end
end
