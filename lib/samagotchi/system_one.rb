# frozen_string_literal: true

require_relative "system_one/errors"
require_relative "system_one/question"
require_relative "system_one/answer"
require_relative "system_one/fake_backend"
require_relative "system_one/http_backend"
require_relative "system_one/client"
require_relative "system_one/runs"
require_relative "system_one/recording"
require_relative "system_one/judgment_settings"
require_relative "system_one/judgments"
require_relative "system_one/log"
require_relative "system_one/record"
require_relative "system_one/similar"
require_relative "system_one/self_protect"
require_relative "system_one/approval_question"
require_relative "system_one/message_approval_question"
require_relative "system_one/approval_label"

module Samagotchi
  # System 1: the cheap judgment model that will, one phase at a time,
  # answer the guardrail asks a user always allows. P1 is the client and its
  # settings; P2a judges every ask a user is about to see and logs the
  # judgment and their answer (SystemOne::Log); P3a is `on` mode: a judgment
  # that passes every gate allows the call once, without asking
  # (SystemOne::Record, SystemOne::SelfProtect). The line a UI shows for an
  # auto-allow is P3b (docs/guardrails.md, "System 1").
  # Every core ask goes through SystemOne::Recording, the seam that saves it
  # as a run, with labels and what came of it (SystemOne::Runs, RunsStore;
  # docs/system-one.md). Bundles ask through SystemOne::Judgments, on the same
  # Client and Recording (chi.judgment, ctx.judge).
  module SystemOne
  end
end
