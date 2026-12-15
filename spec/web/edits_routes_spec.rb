# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require "fileutils"
require "rack/mock"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/bridge_client"
require "samagotchi/llm_context_batch"
require_relative "../support/edit_cases"

# chi web's GET and POST /api/sessions/:id/edits (Web::EditsRoutes): a read
# starts no worker (a live worker with the feature answers, else the
# snapshot's or the file's messages); a change and a dry run start the
# worker and are relayed; an older worker's 404 is the restart words.
RSpec.describe Samagotchi::Web::EditsRoutes do
  let(:state_dir) { Dir.mktmpdir("web-edits") }
  let(:manager) do
    Class.new do
      attr_reader :resume_calls

      def initialize = @resume_calls = []
      def resume_session(id, state_dir: nil) = (@resume_calls << id) && nil
      def session_owner(_id, state_dir: nil) = nil
      def retention_sweep_if_due(state_dir: nil) = nil
    end.new
  end
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: Dir.pwd).tap do |made|
      made.messages = EditCases.chat_entries(EditCases.base_history)
      request = Samagotchi::LLMContextBatch::Request.new(ops: [Samagotchi::LLMContextBatch::Op.new(kind: :drop, refs: ["t2"])],
                                                         note: "x")
      @batch = Samagotchi::LLMContextBatch.call(made.messages, request, actor: "user").batch_id
      made.save(state_dir: state_dir)
    end
  end
  let(:app) { Samagotchi::Web::App.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0) }

  after { FileUtils.rm_rf(state_dir) }

  def call(method, body = nil, id: session.id)
    env = Rack::MockRequest.env_for("/api/sessions/#{id}/edits", "HTTP_HOST" => "127.0.0.1:4567", method: method,
                                                                  input: body && JSON.generate(body))
    status, _headers, resp = app.call(env)
    [status, JSON.parse(resp.first)]
  end

  def features(names) = allow(Samagotchi::WorkerLink).to receive(:live_features).and_return(names)

  def worker_replies(status, body)
    client = instance_double(Samagotchi::BridgeClient)
    allow(client).to receive(:post_edits).and_return(Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body)))
    allow(app).to receive(:live_bridge_client).and_return(client)
    client
  end

  describe "GET" do
    it "builds the list from the session file with no worker, and starts none" do
      features(nil)

      status, body = call("GET")

      expect(status).to eq(200)
      expect(body).to include("v" => 1, "count" => 1)
      expect(body["turns"].first["edits"].first).to include("id" => @batch, "who" => "the user")
      expect(manager.resume_calls).to eq([])
    end

    it "passes a live worker's own list on as it is" do
      features(["llm_context_edits"])
      allow(app).to receive(:bridge_get).with(session.id, "edits").and_return([200, { "v" => 1, "count" => 7 }])

      expect(call("GET")).to eq([200, { "v" => 1, "count" => 7 }])
      expect(manager.resume_calls).to eq([])
    end

    it "builds it from an older worker's snapshot messages, and answers 502 when a worker with the feature fails" do
      features(["restart"])
      allow(app).to receive(:bridge_get_json).with(session.id, "snapshot").and_return({ "snapshot" => { "messages" => [] } })
      expect(call("GET")).to match([200, hash_including("count" => 0)])

      features(["llm_context_edits"])
      allow(app).to receive(:bridge_get).and_return([nil, nil])
      expect(call("GET")).to match([502, hash_including("error" => "bridge_error")])
    end
  end

  describe "POST" do
    it "starts the worker and relays the change, passing its answer and its refusals on" do
      client = worker_replies(202, { status: "accepted", command_id: "c1" })
      body = { "ops" => [{ "op" => "drop", "refs" => ["t1"] }], "note" => "n", "client_id" => "web:tab" }

      expect(call("POST", body)).to eq([202, { "status" => "accepted", "command_id" => "c1" }])
      expect(manager.resume_calls).to eq([session.id])
      expect(client).to have_received(:post_edits).with({ "ops" => [{ "op" => "drop", "refs" => ["t1"] }], "note" => "n" },
                                                        client_id: "web:tab")
      worker_replies(403, { error: "command_not_permitted", detail: "no" })
      expect(call("POST", body)).to eq([403, { "error" => "command_not_permitted", "detail" => "no" }])
    end

    it "says a worker older than the route must restart (501 not_supported), and one that isn't live (503)" do
      worker_replies(404, { error: "not_found" })
      status, body = call("POST", { "ops" => [], "dry_run" => true })
      expect(status).to eq(501)
      expect(body).to include("error" => "not_supported")
      expect(body["detail"]).to include("runs an older chi and can't edit what the model is sent; restart it")

      allow(app).to receive(:live_bridge_client).and_return(nil)
      expect(call("POST", { "ops" => [] }).first).to eq(503)
    end

    it "refuses invalid JSON and an archived session before anything starts" do
      env = Rack::MockRequest.env_for("/api/sessions/#{session.id}/edits", "HTTP_HOST" => "127.0.0.1:4567", method: "POST",
                                                                            input: "nope")
      expect(app.call(env).first).to eq(400)
      allow(Samagotchi::ArchiveStore).to receive(:archived?).and_return(true)
      expect(call("POST", { "ops" => [] })).to match([409, hash_including("error" => "session_archived")])
      expect(manager.resume_calls).to eq([])
    end
  end
end
