# frozen_string_literal: true

# The participants bundle (docs/bundles.md, The participants bundle): the
# participant audience, each active participant's own copy of the session
# from the worker's Bridge, one instance per grant id. Without it a chi
# shares nothing: `chi share` and chi web's Invite refuse, and a worker
# refuses a participant's turns (docs/internals/participants.md).
#
# It gives only the presentation (chi.audience; docs/internals/
# audiences.md): the projector (Projector, projector.rb), the fold (Fold,
# fold.rb) and the seed. Everything else is core's for the participant
# role: the grants it serves, the input filter, the view on disk, and the
# text guard, never-list and gate after the projector. Everything here
# runs on the audience instance's thread behind its poison, or (the
# factories) is a constructor: nothing of it on the owner's turn thread or
# under the owner's lock.
class Plugin
  NAME = "participant"
  # The audience contract it was written against (core refuses another).
  CONTRACT = 1
  # What it emits: the participant page's event types (all of the
  # contract's outputs today).
  OUTPUTS = %w[turn_started turn_completed turn_canceled turn_failed verdict_recorded generation_chunk
               generation_completed context_status working_set_updated generation_retrying tool_call_started
               tool_call_completed turn_enqueued turn_dequeued prompt_restored input_merged question_requested
               question_answered question_cancelled continue_offered continue_resolved].freeze
  # The owner events its feed takes: its outputs' sources and the answer's
  # display (a settle owed to it).
  INTEREST = (OUTPUTS + %w[answer_display]).freeze

  def register(chi)
    chi.audience(NAME, contract: CONTRACT, interest: INTEREST, outputs: OUTPUTS,
                       projector: ->(_viewer) { Projector.new }, fold: -> { Fold.new },
                       # Core's input filter's seed, as the fold takes it.
                       seed: ->(_viewer, value) { value })
    # The owner's /share and /participants (commands.rb): core's two
    # fallbacks of these names give way to them.
    Commands.register(chi)
    # The panel's chip (ctx.panels) and an open panel's refresh: after a
    # change made elsewhere (chi share, an expiry) and at a worker's first
    # look, and after a participant's turn: their spend and "here now"
    # moved (ctx.turn_author is still theirs while :after_turn runs).
    chi.on(:participants_changed) { |_event, ctx| Commands.changed(ctx) }
    chi.on(:after_turn) { |_event, ctx| Commands.changed(ctx) if ctx.turn_author }
  end
end
