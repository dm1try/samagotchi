# frozen_string_literal: true

require "tmpdir"
require "samagotchi/engine"
require "samagotchi/session"
require_relative "support/fake_provider_server"

RSpec.describe "Unknown vision support in conversation history" do
  it "sends the old image and fails again on each later turn after the provider refuses it" do
    server = FakeProviderServer.start
    Dir.mktmpdir("switch-images") do |dir|
      FakeProviderServer.without_webmock do
        server.default("/v1/models", json: { object: "list", data: [{ id: "text-only" }] })
        server.default("/v1/chat/completions", status: 500,
                                               json: FakeProviderServer.fixture("llamacpp_error_500_no_mmproj.hand-written.json"))
        registry = Samagotchi::HostRegistry.new(hosts_config: {
          "box" => { url: server.base_url, api: :openai, remote: true }
        })
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "box:text-only", working_directory: dir)
        ref = Samagotchi::ImageStore.ingest(File.join(dir, session.id),
                                            path: File.expand_path("fixtures/images/tiny.png", __dir__),
                                            resizer: Samagotchi::ImageResizer.new(nil))
        session.messages = [{ role: "user", content: "look", images: [ref] }, { role: "model", content: "ok" }]
        engine = Samagotchi::Engine.new(host_registry: registry, model_name: "box:text-only")
        engine.session_state_dir = dir

        2.times do
          expect { engine.run_turn(session, "next") }.to raise_error(Samagotchi::LLM::VisionUnsupported)
        end

        requests = server.requests.select { |request| request.path == "/v1/chat/completions" }
        expect(requests.size).to eq(2)
        requests.each do |request|
          expect(request.json["messages"].to_s).to include("image_url", "data:image/png;base64,")
        end
        expect(session.messages.flat_map { |message| Array(message[:images]) }).to eq([ref])
      end
    end
  ensure
    server&.stop
  end
end
