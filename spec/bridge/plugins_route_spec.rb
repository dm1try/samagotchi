# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "support/test_kernel"

require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/bridge"
require "samagotchi/bridge_client"
require "samagotchi/guardrails/load_failures"
require "support/bridge_parts"

# GET /session/:id/plugins: what runs in the worker's plugins
# (Plugin::Runtime#state), the feature that says a worker answers it, and
# that it answers with no lock of the Bridge held.
RSpec.describe Samagotchi::Bridge::PluginsRoute do
  include BridgeParts

  let(:state_dir) { Dir.mktmpdir("bridge-plugins") }
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel) }
  let(:runtime) { Samagotchi::Plugin::Runtime.new(failures: Samagotchi::Guardrails::LoadFailures.new) }
  let(:client) do
    Samagotchi::BridgeClient.new(session_id: "s1", port: @sidecar["port"], secret: @sidecar["secret"], read_timeout: 5)
  end

  def record(bundle, text)
    src = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/x/plugin.rb", text]])
    Samagotchi::Plugin::LoadRecord.new(bundle: bundle, code_hash: src.code_hash, namespace: Module.new, counts: { hooks: 1 },
                                       guard: false, source: src, origin: Samagotchi::Plugin::Origin.new(kind: :start))
  end

  before do
    WebMock.allow_net_connect! if defined?(WebMock)
    allow(engine).to receive(:plugin_runtime).and_return(runtime)
    @bridge = Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: state_dir, session_id: "s1", heartbeat_interval: 0.2)
    @bridge.start
    @sidecar = JSON.parse(File.read(File.join(Samagotchi::Session.session_dir("s1", state_dir: state_dir), "bridge.json")))
  end

  after do
    @bridge.stop
    WebMock.disable_net_connect! if defined?(WebMock)
    FileUtils.remove_entry(state_dir)
  end

  it "names the plugins feature in the sidecar" do
    expect(@sidecar["features"]).to include(Samagotchi::WorkerLink::PLUGINS_FEATURE)
  end

  it "answers the state's rows in the wire's keys, and a bundle's kept versions without bytes" do
    first = record("b", "class Plugin; end\n")
    runtime.loaded(first)
    runtime.loaded(second = record("b", "class Plugin; end # trial\n"))
    runtime.versions.failed("b", second.code_hash, hook: "plugin.rb (bundle b) before_turn hook", error: "boom")

    status, body = client.get("plugins")
    expect(status).to eq(200)
    expect(body.keys).to eq(%w[v plugins])
    expect(body["v"]).to eq(1)
    row = body["plugins"].find { |item| item["bundle"] == "b" }
    expect(row).to include("state" => "running", "hash" => second.code_hash, "back" => first.code_hash, "kept" => 2,
                           "failure" => { "kind" => "hook", "hook" => "plugin.rb (bundle b) before_turn hook", "error" => "boom" })
    expect(row).not_to have_key("code_hash")

    status, body = client.get("plugins?bundle=b")
    expect(status).to eq(200)
    expect(body["versions"].map { |version| version.values_at("hash", "state") })
      .to eq([[second.code_hash, "running"], [first.code_hash, "loaded"]])
    expect(body["versions"].first.keys).to eq(%w[hash state failure refused asked dropped origin ran_at])
    expect(body["versions"].first).to include("failure" => { "hook" => "plugin.rb (bundle b) before_turn hook", "error" => "boom" },
                                              "asked" => false, "dropped" => false, "origin" => { "kind" => "start", "path" => nil })
    expect(client.get("plugins?bundle=other").last["versions"]).to eq([])
  end

  it "answers no rows for a session that loads no plugins" do
    allow(engine).to receive(:plugin_runtime).and_return(nil)

    expect(client.get("plugins")).to eq([200, { "v" => 1, "plugins" => [] }])
    expect(client.get("plugins?bundle=b")).to eq([200, { "v" => 1, "plugins" => [], "versions" => [] }])
  end

  it "answers while another thread holds the event log (it takes no lock of the Bridge)" do
    held = Queue.new
    release = Queue.new
    holder = Thread.new { engine.event_log.synchronize { held << true; release.pop } } # thread-ok: joined below
    held.pop
    asker = Thread.new { client.get("plugins") } # thread-ok: joined below
    expect(join!(asker, "the plugins read", timeout: 3).value.first).to eq(200)
  ensure
    release << true
    join!(holder, "the event log holder", timeout: 2) if holder
  end
end
