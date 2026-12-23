# frozen_string_literal: true

require_relative "../background_thread"
require_relative "init"

module Samagotchi
  class RunningNow
    # chi's own threads of this process, by short names: what works beside
    # the jobs. Only the ones started through BackgroundThread: a bundle's
    # raw Thread.new isn't known, so it isn't counted.
    class Threads
      # A thread's name → its word. A key ending in ":" is a prefix; a word
      # ending in a space keeps what follows it. A name not here shows as it is.
      WORDS = {
        "bridge-accept" => "bridge", "context-poller" => "attached context", "idle_scheduler" => "heartbeat",
        "relay-watch" => "relay", "scratch-watch" => "scratch", "idle-recap" => "recap", "side-aside" => "judgment",
        "private-command" => "private command", "anytime-command" => "command",
        "prompt-warmup" => "warmup", "toolkit-warmup" => "warmup", "model-relist" => "model list",
        "delegate-wake" => "delegate report", "plugin-reload-check" => "reload check", "chi-sign-in" => "sign-in",
        "keychain-read" => "keychain",
        "audience:" => "audience ", "side-judgment:" => "judgment ", "model-list:" => "model list",
        "plugin-init:" => "setup", "plugin-stop:" => "plugin stop", "signal:" => "signal"
      }.freeze
      # A command's own name is its word ("/btw").
      COMMAND_PREFIX = "anytime-command:"
      INIT_PREFIX = "plugin-init:"
      # A background task's helpers: the task has a line of its own.
      TASK_HELPERS = /\A(?:task_exit_status\z|task-stop:)/
      private_constant :WORDS, :COMMAND_PREFIX, :INIT_PREFIX, :TASK_HELPERS

      # @param list [#call] → Array<Thread>, the marked ones
      def initialize(list: -> { BackgroundThread.list })
        @list = list
      end

      # @param shown [Array<String>] the ids of the jobs that have a line
      # @param except [Thread, nil] a thread left out: the reader's own
      # @return [Array<String>] sorted, repeats kept
      def names(shown: [], except: nil)
        threads = @list.call.reject { |thread| thread == except }
        threads.map { |thread| BackgroundThread.info(thread).name }
               .reject { |name| TASK_HELPERS.match?(name) || init_shown?(name, shown) }
               .map { |name| word(name) }.sort
      end

      private

      def init_shown?(name, shown)
        name.start_with?(INIT_PREFIX) && shown.include?("#{Init::PREFIX}#{name.delete_prefix(INIT_PREFIX)}")
      end

      def word(name)
        return name.delete_prefix(COMMAND_PREFIX) if name.start_with?(COMMAND_PREFIX)

        prefix, rest = name.split(":", 2)
        word = WORDS[rest ? "#{prefix}:" : name] or return name
        word.end_with?(" ") ? "#{word}#{rest}" : word
      end
    end
  end
end
