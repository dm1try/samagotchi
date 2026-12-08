# frozen_string_literal: true

require "samagotchi/delivery"
require "samagotchi/session_manager"
require "samagotchi/worker_link"
require "samagotchi/worker_sidecar"

# An invite starts a session that has no worker
# (SessionAccess::Local#start_for_invite: the wake's resume, then its
# wait): stubbed, so no spec forks a worker or waits out
# INVITE_START_WAIT. Include it in the example group.
module InviteStart
  # +up+: the started worker's Bridge comes in the wait (else the wait
  # runs out: the invite's +starting+).
  # @return [Array<String>] the ids started, filled as they are
  def stub_invite_start(up: true)
    started = []
    allow(Samagotchi::SessionManager).to receive(:resume_session) { |id, **| started << id }
    link = if up
             Samagotchi::WorkerLink::Live.new(sidecar: Samagotchi::WorkerSidecar.new(port: 1, session_id: "started"))
           else
             Samagotchi::WorkerLink::None.new
           end
    allow(Samagotchi::WorkerLink).to receive(:await).and_return(link)
    started
  end

  # The session's worker runs and serves participants (its Bridge is
  # never asked: ShareTerms and the wake read only its link).
  def stub_live_worker(id)
    sidecar = Samagotchi::WorkerSidecar.new(port: 1, session_id: id, features: [Samagotchi::Delivery::PARTICIPANT_ROLE_FEATURE],
                                            audiences: { "participant" => 1 })
    allow(Samagotchi::WorkerLink).to receive(:resolve).and_return(Samagotchi::WorkerLink::Live.new(sidecar: sidecar))
  end
end
