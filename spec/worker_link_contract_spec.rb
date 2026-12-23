# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/test_kernel"

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/worker_link"
require "support/bridge_parts"

# What a client of WorkerLink::PROTOCOL relies on a worker to have: the
# sidecar keys it reads (with their JSON type), the Bridge routes it calls and
# the feature names it gates on. Removal-only: a worker may add to them under
# the same protocol, but an older client drives a newer worker on this list, so
# removing, renaming or retyping an entry is a protocol bump (the policy:
# WorkerLink::PROTOCOL's comment, docs/releasing.md). On a bump, keep the old
# list as history and start a new one under the new number.
module WorkerLinkContract
  LISTS = {
    1 => {
      sidecar: { "port" => "integer", "bind" => "string", "session_id" => "string", "started_at" => "string",
                 "version" => "string", "features" => "array", "epoch" => "string", "secret" => "string",
                 "pid" => "integer", "protocol" => "integer" },
      routes: [
        %w[GET stream], %w[POST cancel], %w[POST answer], %w[POST question/dismiss], %w[POST guardrails/wrong],
        %w[POST turn], %w[POST turn/dequeue], %w[POST command], %w[POST exit], %w[GET holds], %w[POST holds/stop],
        %w[GET activity], %w[POST recap], %w[POST relay], %w[POST relay/status], %w[POST tasks/stop], %w[GET state],
        %w[GET stats], %w[GET snapshot], %w[GET tail], %w[GET working_set/item], %w[POST blocks/fix], %w[GET plugins],
        %w[GET edits], %w[POST edits], %w[POST command/stop], %w[GET running], %w[POST running/stop]
      ],
      features: %w[restart task_stop reparent delivery turn_ids verify revise unqueue review_turns pair_turns
                   turn_drawings activity objectives_track participant_steer cancel_turn_id participant_revise
                   participant_client_id working_set_item block_fix agent_sender ask_session reply_for peer_mail
                   plugins llm_context_edits running_now]
    }
  }.freeze

  FIX = "bump WorkerLink::PROTOCOL (owner OK + CHANGELOG line) and start a new list under it; " \
        "removing it from the list is not the fix"
end

RSpec.describe "WorkerLink protocol contract" do
  include BridgeParts

  def json_type(value)
    case value
    when Integer then "integer"
    when Float then "number"
    when String then "string"
    when Array then "array"
    when Hash then "object"
    when true, false then "boolean"
    else "null"
    end
  end

  # @return [Array<String>] one line per contract entry the worker lacks
  def contract_breaks(contract, protocol:, sidecar:, routes:, features:)
    list = contract[protocol] or
      return ["no contract list for WorkerLink::PROTOCOL #{protocol}: add one to spec/worker_link_contract_spec.rb"]

    breaks = list[:sidecar].filter_map do |key, type|
      actual = sidecar.key?(key) ? json_type(sidecar[key]) : "missing"
      "sidecar key #{key} (#{type}, the worker writes #{actual})" unless actual == type
    end
    breaks += (list[:routes] - routes).map { |method, path| "route #{method} #{path}" }
    breaks += (list[:features] - features).map { |name| "feature #{name}" }
    breaks.map { |entry| "#{entry}: #{WorkerLinkContract::FIX}" }
  end

  describe "a real Bridge" do
    let(:state_dir) { Dir.mktmpdir("worker-link-contract") }
    let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
    let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: state_dir) }

    before { WebMock.allow_net_connect! if defined?(WebMock) }

    after do
      @bridge&.stop
      WebMock.disable_net_connect! if defined?(WebMock)
    end

    it "keeps every sidecar key, route and feature of its protocol's list" do
      engine.session = session
      @bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir,
                                       session_id: session.id, heartbeat_interval: 0.2)
      @bridge.start
      sidecar = JSON.parse(File.read(Samagotchi::WorkerSidecar.path(Samagotchi::Session.session_dir(session.id, state_dir: state_dir))))

      breaks = contract_breaks(WorkerLinkContract::LISTS, protocol: Samagotchi::WorkerLink::PROTOCOL, sidecar: sidecar,
                                         routes: Samagotchi::Bridge::ROUTES.keys, features: Samagotchi::Bridge::FEATURES)
      expect(breaks).to be_empty, breaks.join("\n")
    end
  end

  describe "#contract_breaks" do
    let(:sidecar) { { "port" => 4000, "pid" => 1 } }

    it "names each removed route, retyped sidecar key and dropped feature, and passes extras" do
      contract = { 1 => { sidecar: { "port" => "string", "pid" => "integer" }, routes: [%w[GET state], %w[POST gone]],
                          features: %w[restart nope] } }

      breaks = contract_breaks(contract, protocol: 1, sidecar: sidecar.merge("extra" => true),
                                         routes: [%w[GET state], %w[GET new]], features: %w[restart more])

      expect(breaks).to eq(["sidecar key port (string, the worker writes integer): #{WorkerLinkContract::FIX}",
                            "route POST gone: #{WorkerLinkContract::FIX}", "feature nope: #{WorkerLinkContract::FIX}"])
    end

    it "fails when PROTOCOL has no list" do
      expect(contract_breaks({ 1 => WorkerLinkContract::LISTS[1] }, protocol: 2, sidecar: sidecar, routes: [], features: []))
        .to eq(["no contract list for WorkerLink::PROTOCOL 2: add one to spec/worker_link_contract_spec.rb"])
    end
  end
end
