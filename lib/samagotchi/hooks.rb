# frozen_string_literal: true

require_relative "hooks/payloads"
require_relative "hooks/registry"
require_relative "hooks/loader"
require_relative "hooks/stream_watch"

module Samagotchi
  # Thin wrapper that exposes the Hooks::Registry and Hooks::Loader
  # (config.yml's hooks; a bundle's hook through its plugin, Plugin::Api#on).
  #
  # The Engine holds an instance of Hooks::Registry and provides:
  # - #register_hook(name, &block) — register a turn-scoped hook
  # - #unregister_hook(name)        — remove a hook
  # - #clear_hooks                  — auto-cleaned after each run_turn
  #
  # Hook event vocabulary:
  #   :before_turn        — before the turn starts
  #   :after_turn         — after the turn completes (success or cancel)
  #   :before_generation  — before calling the LLM API
  #   :after_generation   — after LLM returns, before tool parse
  #   :generation_progress — while a response streams, batched (StreamWatch);
  #                         event[:stop_generation] cuts it, the turn goes on
  #   :before_tool_call   — before a tool is dispatched: vote with event[:guardrail].deny!/ask!
  #                         (or the older event[:blocked]=true + event[:block_reason]); the
  #                         event also has context: and targets: (docs/guardrails.md)
  #   :question_asked     — a question of the model's (ask_user_question) or an approval of its
  #                         call is about to open: event[:refs] attaches refs to the asking
  #                         reply (QuestionAsked)
  #   :after_tool_call    — after tool execution, before result injection
  #   :peer_wait_ended    — between turns: a /<peer> pair wait ran out with no peer
  #                         (PeerWaitExpiry): {peer:, session_id:, minutes:}
  #   :participants_changed — between turns: someone was invited, revoked or
  #                         expired (Engine#announce_participants), and once at a
  #                         worker's first look: {session_id:, participants:,
  #                         joined:, left:}
  module Hooks
    # Every event a hook can be registered for, in a turn's order
    # (docs/hooks.md). Plugin::Api#on takes any symbol: `chi bundle check`
    # warns on one not here.
    EVENTS = %i[session_start before_turn before_generation generation_progress after_generation before_tool_call
                question_asked after_tool_call after_turn session_end peer_wait_ended participants_changed].freeze
  end
end
