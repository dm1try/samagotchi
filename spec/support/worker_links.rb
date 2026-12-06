# frozen_string_literal: true

require "samagotchi/worker_link"
require "samagotchi/worker_sidecar"
require "samagotchi/bridge_client"

# WorkerLink outcomes for stubs: a spec that stubs WorkerLink.resolve or
# .await (or chi web's #worker_link) returns one of these where it used to
# return a sidecar or a client. Include it in the example group.
module WorkerLinks
  # A Live outcome for +sidecar+. With +client+ (a spec's BridgeClient
  # double), a verified double of one whose #client is that client, so a
  # caller that makes the client from the link gets the spec's own.
  # @param sidecar [WorkerSidecar, Hash, nil] a sidecar, or its fields
  # @return [Samagotchi::WorkerLink::Live]
  def live_link(sidecar = nil, client: nil)
    sidecar = Samagotchi::WorkerSidecar.new(**sidecar) if sidecar.is_a?(Hash)
    return Samagotchi::WorkerLink::Live.new(sidecar: sidecar) unless client

    instance_double(Samagotchi::WorkerLink::Live, live?: true, worker_owned?: true, sidecar: sidecar, port: sidecar&.port,
                                                  client: client)
  end

  # @return [Samagotchi::WorkerLink::None]
  def none_link = Samagotchi::WorkerLink::None.new

  # The show's snapshot read as one stubbed GET of the Bridge: a Live worker on
  # +port+ whose Bridge answers [status, body] ([nil, nil]: no reply at all).
  # SessionShow#live_snapshot asks the Bridge once, with its status, so a spec
  # that gives the show a live worker needs the link as well as the body.
  # Its worker serves the participant audience (+audiences+).
  def stub_snapshot_get(app, id, body, status: 200, port: 4321, audiences: { "participant" => 1 })
    allow(app).to receive(:worker_link).and_return(live_link({ port: port, version: Samagotchi::VERSION,
                                                               protocol: Samagotchi::WorkerLink::PROTOCOL, audiences: audiences }))
    allow(app).to receive(:bridge_get).and_call_original
    allow(app).to receive(:bridge_get).with(id, "snapshot").and_return([status, body])
  end

  # A participant's audience snapshot (GET …/audience/participant/snapshot)
  # as the stubbed worker's Bridge answers it for +viewer+ (a grant id), and
  # the owner's state its show reads beside it (+state+:
  # session_state_snapshot's value). Call after #stub_snapshot_get.
  def stub_audience_get(app, id, viewer, body, status: 200, state: nil)
    path = Samagotchi::BridgeClient.audience_path("participant", "snapshot", viewer: viewer)
    allow(app).to receive(:bridge_get).with(id, path).and_return([status, body])
    allow(app).to receive(:bridge_get_json).with(id, "state").and_return(state && { "session_state_snapshot" => state })
  end
end
