# frozen_string_literal: true

require_relative "message_time"

module Samagotchi
  # The line a /model switch leaves in the conversation where it happened:
  # "model: gemma-4 → qwen-3.5 · Dec 3, 09:31". A between-turns hook notice
  # (hook "model"), so it lives in the Bridge's CardStore (cards.json, its own
  # cap class there), never in session.messages: the model never reads it,
  # and a participant never gets it (Web::ParticipantView drops hook notices).
  # The web draws it as a quiet divider, a terminal prints "model> …".
  #
  # Emitted by SessionCommands#switch_model only (a typed or picked /model,
  # its --yes, chi --model X --attach, a schedule's /model line): a resume and
  # the one-shot also switch, and are not switches the user made. Only when
  # the resolved ref changed and the session has a model reply, the same
  # condition that makes /model ask first (CacheConfirm).
  module ModelSwitchMark
    # The notice's hook (the in-turn "model:" rows of a served follow share
    # it; a mark is never in a turn).
    HOOK = "model"
    # The worker draws the mark (Bridge::FEATURES): the page leaves a picked
    # switch's command lines out only then.
    FEATURE = "model_mark"

    module_function

    # @param from [String] the model the bar showed before (its name: an
    #   alias as typed, else host:id)
    # @param to [String] the one it shows now
    # @param now [Time] the worker's clock
    # @return [String] "gemma-4 → qwen-3.5 · Dec 3, 09:31"
    def text(from:, to:, now: MessageTime.now)
      "#{from} → #{to} · #{now.localtime.strftime("%b %-d, %H:%M")}"
    end

    # Whether a CardStore entry (symbol or string keys and type, as the
    # store or its saved file holds it) is a mark: a hook notice of HOOK
    # outside any turn.
    def mark?(entry)
      return false unless entry.is_a?(Hash)

      type = entry[:type] || entry["type"]
      hook = entry.key?(:hook) ? entry[:hook] : entry["hook"]
      in_turn = entry.key?(:in_turn) ? entry[:in_turn] : entry["in_turn"]
      type.to_s == "hook_notice" && hook.to_s == HOOK && in_turn == false
    end
  end
end
