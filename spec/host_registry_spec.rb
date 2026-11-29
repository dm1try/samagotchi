# frozen_string_literal: true

require "samagotchi/host_registry"
require "samagotchi/model_catalog"

RSpec.describe Samagotchi::HostRegistry do
  let(:registry) do
    described_class.new(hosts_config: {
      "default" => { host: "localhost", port: 8080 },
      "box" => { host: "box.test", port: 8081 }
    })
  end

  describe "#inspect" do
    it "names the hosts, key variables and declared models, never an environment value" do
      env = { "BOX_KEY" => "sk-secret-value", "HOME" => "/home/secret-home" }
      keyed = described_class.new(hosts_config: {
        "box" => { url: "https://box.test/v1", api_key_env: "BOX_KEY",
                   models: Samagotchi::HostModel.parse_map(["m1"], "spec") }
      }, env: env)

      [keyed.inspect, keyed.pretty_inspect, [keyed].inspect].each do |text|
        expect(text).to include("box(https://box.test/v1", "key=BOX_KEY", "models=m1")
        expect(text).not_to include("sk-secret-value")
        expect(text).not_to include("secret-home")
      end
    end
  end

  describe "#resolve" do
    before { allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({}) }

    it "routes a host-qualified model to its host and strips the prefix" do
      target = registry.resolve("box:gemma4-26b")

      expect(target.entry.name).to eq("box")
      expect(target.bare_model).to eq("gemma4-26b")
      expect(target.client).to be(registry.entries["box"].client)
      expect(target.root_url).to eq("http://box.test:8081")
      expect(target.openai_base_url).to eq("http://box.test:8081/v1")
    end

    it "sends an unqualified model to the default host as is" do
      target = registry.resolve("Gemma-4B-it")

      expect(target.entry.name).to eq("default")
      expect(target.bare_model).to eq("Gemma-4B-it")
      expect(target.model).to eq("Gemma-4B-it")
    end

    it "routes by alias and sends the alias's target" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({ "small" => "box:gemma-small" })
      target = registry.resolve("small")

      expect(target.entry.name).to eq("box")
      expect(target.bare_model).to eq("gemma-small")
      expect(target.model).to eq("small")
    end

    it "gives each host's client the host's config name, for its error lines" do
      expect(registry.entries["box"].client.host_name).to eq("box")
      expect(registry.entries["default"].client.host_name).to eq("default")
    end

    it "keeps one client per host, so per-client caches (the /props window) survive" do
      expect(registry.resolve("box:a").client).to be(registry.resolve("box:b").client)
    end
  end

  describe "#sent_model_id (the one source of the id a host is sent)" do
    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases)
        .and_return({ "small" => "box:gemma-small", "plain" => "gemma-x" })
    end

    shapes = {
      "a bare id" => %w[Gemma-4B-it Gemma-4B-it Gemma-4B-it],
      "a host:id ref" => ["box:gemma4-26b", "gemma4-26b", "box:gemma4-26b"],
      "an alias naming a host" => ["small", "gemma-small", "box:gemma-small"],
      "an alias naming none" => %w[plain gemma-x gemma-x],
      "a host-qualified alias" => ["box:small", "gemma-small", "box:gemma-small"],
      "an unknown prefix" => ["nohost:m1", "nohost:m1", "nohost:m1"]
    }

    shapes.each do |shape, (raw, id, ref)|
      it "is what resolve sends for #{shape} (#{raw}), and the turn ref is the stored ref" do
        expect(registry.sent_model_id(raw)).to eq(id)
        expect(registry.sent_model_id(raw)).to eq(registry.resolve(raw).bare_model)
        expect(registry.bare_name(raw)).to eq(id)
        expect(registry.turn_ref(raw)).to eq(ref)
        expect(registry.turn_ref(raw)).to eq(registry.model_ref(raw).ref)
      end
    end

    it "never resolves, looks a bare id up, or asks a host" do
      allow(registry).to receive(:resolve).and_raise(RuntimeError, "registry broken")
      allow(registry).to receive(:hosts_with_model).and_raise(RuntimeError, "no lookup")
      allow(registry).to receive(:list_models_for).and_raise(RuntimeError, "no listing")

      expect(registry.sent_model_id("Gemma-4B-it")).to eq("Gemma-4B-it")
      expect(registry.sent_model_id("small")).to eq("gemma-small")
      expect(registry.turn_ref("small")).to eq("box:gemma-small")
    end
  end

  describe "a served ref (main:served: the one model the host lists now)" do
    let(:listed) { [%w[inkling-q4]] }
    let(:probes) { [] }

    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({ "splash" => "box:served" })
      allow(registry).to receive(:probe_models) do |entry|
        probes << entry.name
        listed.first.map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }
      end
    end

    it "sends the word, on its host and the host's client, while nothing is known: no request, no raise" do
      target = registry.resolve("box:served")

      expect(target.entry.name).to eq("box")
      expect(target.bare_model).to eq("served")
      expect(target.client).to be(registry.find_entry("box").client)
      expect(registry.turn_ref("box:served")).to eq("box:served")
      expect(probes).to be_empty
    end

    it "resolves to the id a listing found, for every reader of the sent id" do
      expect(registry.refresh_served!("box:served").id).to eq("inkling-q4")

      expect(registry.resolve("box:served").bare_model).to eq("inkling-q4")
      expect(registry.sent_model_id("box:served")).to eq("inkling-q4")
      expect(registry.turn_ref("box:served")).to eq("box:inkling-q4")
      expect(registry.model_ref("box:served").ref).to eq("box:served")
    end

    it "takes a pinned id over the lookup, and ignores a pin for any other ref" do
      registry.refresh_served!("box:served")

      expect(registry.resolve("box:served", served_id: "pinned").bare_model).to eq("pinned")
      expect(registry.sent_model_id("box:served", served_id: "pinned")).to eq("pinned")
      expect(registry.resolve("box:gemma", served_id: "pinned").bare_model).to eq("gemma")
    end

    it "goes to the default host when bare, in any case" do
      registry.refresh_served!("Served")

      expect(probes).to eq(%w[default])
      expect(registry.resolve("SERVED").entry.name).to eq("default")
      expect(registry.sent_model_id("served")).to eq("inkling-q4")
    end

    it "follows through an alias of it" do
      registry.refresh_served!("splash")

      expect(registry.resolve("splash")).to have_attributes(bare_model: "inkling-q4")
      expect(registry.resolve("splash").entry.name).to eq("box")
    end

    it "leaves its own names out of the models: lookup names, keeping an alias's" do
      registry.refresh_served!("box:served")

      expect(registry.lookup_names("box:served", resolved: "box:served")).to eq(%w[inkling-q4])
      expect(registry.lookup_names("splash", resolved: "box:served")).to eq(%w[splash inkling-q4])
    end

    it "lets a Stop (the thread's probe cancel) cut the turn-start listing" do
      allow(registry).to receive(:probe_models).and_call_original
      chat = described_class.new(hosts_config: { "main" => { url: "http://127.0.0.1:9/v1", api: "openai" } })
      stopped = Samagotchi::CancellationController.new.tap { |c| c.cancel!(:user_interrupt) }
      before = Samagotchi::Client.swap_probe_cancel(stopped)
      begin
        expect { chat.probe_models(chat.find_entry("main")) }.to raise_error(Samagotchi::LLM::RequestCancelled)
        expect(chat.refresh_served!("main:served").error).to be_a(Samagotchi::LLM::RequestCancelled)
      ensure
        Samagotchi::Client.swap_probe_cancel(before)
      end
    end

    it "is no served ref for an id that only contains the word" do
      expect(registry.served?("box:served-q4")).to be(false)
      expect(registry.refresh_served!("box:gemma")).to be_nil
    end
  end

  describe "#alias_note" do
    it "says what an alias became and on which host; nil for a plain id" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases)
        .and_return({ "splash" => "gemma-x", "small" => "box:gemma-small" })

      expect(registry.alias_note("splash")).to eq("splash is an alias: gemma-x on host default")
      expect(registry.alias_note("small")).to eq("small is an alias: gemma-small on host box")
      expect(registry.alias_note("gemma-x")).to be_nil
      expect(registry.alias_note("box:gemma-x")).to be_nil
    end
  end

  describe "a bare id declared under hosts.<name>.models" do
    def declared(*ids) = Samagotchi::HostModel.parse_map(ids, "spec")

    let(:registry) do
      described_class.new(hosts_config: {
        "default" => { host: "localhost", port: 8080 },
        "box" => { host: "box.test", port: 8081 },
        "work" => { host: "gateway.example", port: 443, models: declared("rr/X", "rr/shared") },
        "other" => { host: "other.example", port: 443, models: declared("rr/shared") }
      })
    end

    before { allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({}) }

    def list(hosts_ids)
      allow(registry).to receive(:list_models_for) do |entry|
        Array(hosts_ids[entry.name]).map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }
      end
      registry.list_all_models
    end

    it "goes to the declaring host before any /models, by case, sent as typed" do
      target = registry.resolve("RR/x")

      expect(target.entry.name).to eq("work")
      expect(target.bare_model).to eq("RR/x")
    end

    it "goes to the first declaring host in hosts: order, and to the default host when it is one" do
      expect(registry.resolve("rr/shared").entry.name).to eq("work")

      list("default" => ["rr/shared"])
      expect(registry.resolve("rr/shared").entry.name).to eq("default")
    end

    it "goes to the default host when it declares the id too, whatever the hosts: order" do
      declaring_default = described_class.new(hosts_config: {
        "work" => { host: "gateway.example", port: 443, models: declared("rr/both") },
        "default" => { host: "localhost", port: 8080, models: declared("rr/both") }
      })

      expect(declaring_default.resolve("rr/both").entry.name).to eq("default")
    end

    it "orders listing and declaring hosts alike, by hosts: order" do
      list("box" => ["rr/x"])

      expect(registry.resolve("rr/x").entry.name).to eq("box")
      expect(registry.resolve("rr/shared").entry.name).to eq("work")
    end

    it "leaves a host-qualified ref alone" do
      expect(registry.resolve("other:rr/x").entry.name).to eq("other")
      expect(registry.resolve("box:rr/shared").entry.name).to eq("box")
    end
  end

  describe "client_override" do
    let(:stub) { double("client") }

    it "is the client of every target and of client_for_model" do
      registry.client_override = stub

      expect(registry.resolve("box:gemma4-26b").client).to be(stub)
      expect(registry.resolve("Gemma-4B-it").client).to be(stub)
      expect(registry.client_for_model("box:x").first).to be(stub)
    end

    it "is used to list models" do
      registry.client_override = stub
      allow(stub).to receive(:list_models).and_return([{ "id" => "m" }])

      expect(registry.list_all_models.values.map { |r| r.models.map(&:id) }).to all(eq(["m"]))
    end
  end

  describe "model lists from each host's adapter" do
    let(:registry) do
      described_class.new(hosts_config: {
        "box" => { name: "box", host: "box.test", port: 8081 },
        "oai" => { name: "oai", host: "oai.test", port: 8000, api: :openai },
        "fw" => { name: "fw", host: "api.example.test", port: 443, scheme: "https", api: :openai,
                  url: "https://api.example.test/v1", api_key_env: "FW_KEY" }
      }, clock: -> { clock.first })
    end
    let(:clock) { [1000.0] }

    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({})
      allow(registry.entries["box"].client).to receive(:list_models)
        .and_return([{ "id" => "gemma-4-26b", "status" => "loaded" }])
      allow(registry.adapter_for(registry.entries["oai"])).to receive(:list_models)
        .and_return([Samagotchi::LLM::ModelInfo.new(id: "qwen-local", context_window: 32_768, supports_tools: nil, raw: {})])
      allow(registry.adapter_for(registry.entries["fw"])).to receive(:list_models)
        .and_return([Samagotchi::LLM::ModelInfo.new(id: "accounts/x/models/llama-v3", context_window: 131_072, supports_tools: true, raw: {})])
    end

    it "lists every host's models as ModelInfo, raw hosts' hashes included" do
      results = registry.list_all_models

      expect(results["box"].models.first).to have_attributes(id: "gemma-4-26b", raw: { "id" => "gemma-4-26b", "status" => "loaded" })
      expect(results["oai"].models.map(&:id)).to eq(["qwen-local"])
      expect(results["fw"].models.first.context_window).to eq(131_072)
    end

    it "logs a host whose list failed, and lists the others" do
      allow(registry.adapter_for(registry.entries["oai"])).to receive(:list_models).and_raise(Errno::ECONNREFUSED)
      allow(Samagotchi::Log).to receive(:warn).and_call_original

      results = registry.list_all_models

      expect(results["oai"]).to have_attributes(models: [], error: a_string_including("Connection refused"))
      expect(results["box"].models.map(&:id)).to eq(["gemma-4-26b"])
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:model, "list_failed", hash_including(host: "oai", error: "Errno::ECONNREFUSED"))
    end

    it "keeps a failed host's error without its name, so the listing's warnings name each host once" do
      reset = Errno::ECONNRESET.new
      allow(registry.adapter_for(registry.entries["oai"])).to receive(:list_models)
        .and_raise(Samagotchi::LLM::RetryExhausted.new(attempts: 3, last_error: reset, label: "oai"))
      allow(registry.adapter_for(registry.entries["fw"])).to receive(:list_models)
        .and_raise(Samagotchi::LLM::ConnectionRefused.new(host: "fw"))

      results = registry.list_all_models

      expect(results["oai"].error).to eq("request failed after 3 attempts: Errno::ECONNRESET: #{reset.message}")
      expect(Samagotchi::ModelCatalog.listing(results, registry: registry).warnings)
        .to eq(["fw: connection refused", "oai: request failed after 3 attempts: Errno::ECONNRESET: #{reset.message}"])
    end

    it "calls a host remote when it has an API key variable or an https url" do
      expect(registry.entries.transform_values(&:remote?)).to eq("box" => false, "oai" => false, "fw" => true)
    end

    it "routes to a remote host only by exact id, never by a substring" do
      registry.list_all_models

      expect(registry.resolve("accounts/x/models/llama-v3").entry.name).to eq("fw")
      expect(registry.resolve("llama-v3").entry.name).not_to eq("fw")
      expect(registry.resolve("gemma-4").entry.name).to eq("box")
    end

    it "keeps one adapter per host, which remembers a remote list for 10 minutes and a local one for a minute" do
      first = registry.adapter_for(registry.entries["fw"])
      expect(registry.adapter_for(registry.entries["fw"])).to be(first)
      expect(registry.adapter_for(registry.entries["fw"]).models_ttl).to eq(600)
      expect(registry.adapter_for(registry.entries["oai"]).models_ttl).to eq(60)
    end

    it "limits the wait for a first token on remote hosts only, unless configured" do
      expect(registry.entries.transform_values(&:first_token_limit)).to eq("box" => nil, "oai" => nil, "fw" => 120)
      expect(registry.adapter_for(registry.entries["fw"]).first_token_timeout).to eq(120)
      expect(registry.adapter_for(registry.entries["oai"]).first_token_timeout).to be_nil
    end

    it "takes the host's first_token_timeout, then server.first_token_timeout; 0 turns it off" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("server.first_token_timeout").and_return(30)
      configured = described_class.new(hosts_config: {
        "box" => { name: "box", host: "box.test", port: 8081, first_token_timeout: 200 },
        "oai" => { name: "oai", host: "oai.test", port: 8000, api: :openai },
        "fw" => { name: "fw", host: "api.example.test", port: 443, scheme: "https", api: :openai,
                  url: "https://api.example.test/v1", api_key_env: "FW_KEY", first_token_timeout: 0 }
      })

      expect(configured.entries.transform_values(&:first_token_limit)).to eq("box" => 200, "oai" => 30, "fw" => nil)
      expect(configured.entries["box"].client.first_token_timeout).to eq(200)
    end

    it "limits a stream's idle time on remote hosts only (120 s), unless configured" do
      expect(registry.entries.transform_values(&:stream_idle_limit)).to eq("box" => nil, "oai" => nil, "fw" => 120)
      expect(registry.adapter_for(registry.entries["fw"]).stream_idle_timeout).to eq(120)
      expect(registry.adapter_for(registry.entries["oai"]).stream_idle_timeout).to be_nil
      expect(registry.entries["box"].client.stream_idle_timeout).to be_nil
    end

    it "takes the host's stream_idle_timeout, then server.stream_idle_timeout; 0 turns it off" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("server.stream_idle_timeout").and_return(45)
      configured = described_class.new(hosts_config: {
        "box" => { name: "box", host: "box.test", port: 8081, stream_idle_timeout: 300 },
        "oai" => { name: "oai", host: "oai.test", port: 8000, api: :openai },
        "fw" => { name: "fw", host: "api.example.test", port: 443, scheme: "https", api: :openai,
                  url: "https://api.example.test/v1", api_key_env: "FW_KEY", stream_idle_timeout: 0 }
      })

      expect(configured.entries.transform_values(&:stream_idle_limit)).to eq("box" => 300, "oai" => 45, "fw" => nil)
      expect(configured.entries["box"].client.stream_idle_timeout).to eq(300)
      expect(configured.adapter_for(configured.entries["oai"]).stream_idle_timeout).to eq(45)
    end

    it "reuses a host's list within its TTL unless forced" do
      registry.list_all_models
      clock[0] += 120

      registry.list_all_models(force: false)

      expect(registry.adapter_for(registry.entries["fw"])).to have_received(:list_models).once
      expect(registry.entries["box"].client).to have_received(:list_models).twice
    end
  end

  describe "#list_all_models(wait:)" do
    # The slow host's thread outlives a short wait and saves its list once
    # released: into a state dir of the examples' own (the registry's env,
    # not ENV, which the thread may read after the example), and waited for
    # before that dir goes, so no late save writes into a removed dir.
    let(:state_home) { Dir.mktmpdir("list-wait-registry") }
    let(:env) { ENV.to_h.merge("XDG_STATE_HOME" => state_home) }
    let(:registry) do
      described_class.new(hosts_config: {
        "default" => { host: "localhost", port: 8080 },
        "slow" => { host: "slow.test", port: 8081 }
      }, env: env)
    end
    let(:release) { Queue.new }

    def slow_list_saved = wait_for("the slow host's late list save") { Samagotchi::ModelListStore.find("slow", env: env) }

    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({})
      allow(registry.entries["default"].client).to receive(:list_models).and_return([{ "id" => "fast-model" }])
      allow(registry.entries["slow"].client).to receive(:list_models) do
        release.pop
        [{ "id" => "late-model" }]
      end
    end

    after do
      release << :go
      slow_list_saved
    ensure
      FileUtils.rm_rf(state_home)
    end

    def mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    it "answers within the wait: a stalled host reports no answer, the others list" do
      started = mono
      results = registry.list_all_models(wait: 0.1)

      # not the stalled host's time: it answers only once released, after the example
      expect(mono - started).to be < time_bound(2)
      expect(results["default"].models.map(&:id)).to eq(["fast-model"])
      expect(results["slow"]).to have_attributes(models: [], error: "no answer in 0.1 s")
    end

    it "returns a snapshot a late thread doesn't change, and stores no partial listing" do
      results = registry.list_all_models(wait: 0.05)
      release << :go
      expect(slow_list_saved.ids).to eq(["late-model"])

      expect(results["slow"].error).to eq("no answer in 0.05 s")
      expect(registry.cached_results).to be_nil
      # Not from a model index (none is stored) but from the list the late
      # thread saved (ModelListStore): the slow host's id isn't missed.
      expect(registry.resolve("late-model").entry.name).to eq("slow")
    end

    it "waits for every host and stores the listing when all answer in time" do
      release << :go
      results = registry.list_all_models(wait: 2)

      expect(results["slow"].models.map(&:id)).to eq(["late-model"])
      expect(registry.cached_results).to eq(results)
      expect(registry.resolve("late-model").entry.name).to eq("slow")
    end
  end

  # A process that never listed a host (a worker spawned by
  # `chi send --new --model splash`) routes a bare id, or an alias's bare
  # target, by the hosts' saved lists (ModelListStore) before falling back
  # to the default host.
  describe "a bare id another process saw a host list (ModelListStore)" do
    let(:registry) do
      described_class.new(hosts_config: {
        "main" => { host: "localhost", port: 8081 },
        "splash" => { host: "localhost", port: 8082 },
        "other" => { host: "localhost", port: 8083 }
      })
    end
    let(:state_home) { Dir.mktmpdir("saved-lists-registry") }

    around do |example|
      with_env("XDG_STATE_HOME" => state_home) { example.run }
    ensure
      FileUtils.rm_rf(state_home)
    end

    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases)
        .and_return({ "splash" => "incoai/Qwen3.8-27B-Splash" })
    end

    it "goes to the host whose saved list has the alias's target, the alias named as a host too" do
      Samagotchi::ModelListStore.save("splash", %w[incoai/Qwen3.8-27B-Splash])
      target = registry.resolve("splash")

      expect(target.entry.name).to eq("splash")
      expect(target.bare_model).to eq("incoai/Qwen3.8-27B-Splash")
    end

    it "prefers the default host when its saved list has the id too" do
      Samagotchi::ModelListStore.save("splash", %w[incoai/Qwen3.8-27B-Splash])
      Samagotchi::ModelListStore.save("main", %w[incoai/Qwen3.8-27B-Splash])

      expect(registry.resolve("splash").entry.name).to eq("main")
    end

    it "ignores a stale saved list and an unconfigured host's, going to the default host" do
      old = Time.now.to_i - Samagotchi::ModelListStore::TTL_SECONDS - 60
      Samagotchi::ModelListStore.save("splash", %w[incoai/Qwen3.8-27B-Splash], at: old)
      Samagotchi::ModelListStore.save("gone", %w[incoai/Qwen3.8-27B-Splash])

      expect(registry.resolve("splash").entry.name).to eq("main")
    end

    it "goes by this process's own listing over the saved lists" do
      Samagotchi::ModelListStore.save("splash", %w[incoai/Qwen3.8-27B-Splash])
      allow(registry).to receive(:list_models_for) do |entry|
        ids = entry.name == "other" ? %w[incoai/Qwen3.8-27B-Splash] : []
        ids.map { |id| Samagotchi::LLM::ModelInfo.new(id: id, context_window: nil, supports_tools: nil, raw: {}) }
      end
      registry.list_all_models

      expect(registry.resolve("splash").entry.name).to eq("other")
    end
  end

  describe "#list_models (one host, for the spawn-time model check)" do
    let(:registry) do
      described_class.new(hosts_config: {
        "box" => { host: "box.test", port: 8081 },
        "oai" => { host: "oai.test", port: 8000, api: :openai }
      })
    end
    let(:state_home) { Dir.mktmpdir("model-check-registry") }
    let(:config_home) { Dir.mktmpdir("model-check-registry-config") }
    # A registry built with its own env (model_profile.rb, self_report.rb):
    # its saved list belongs under that env's state dir, not ENV's.
    let(:custom_home) { Dir.mktmpdir("model-check-registry-custom") }

    around do |example|
      with_env("XDG_STATE_HOME" => state_home, "XDG_CONFIG_HOME" => config_home) do
        Samagotchi::Config.reload!(cli_overrides: {})
        example.run
      ensure
        Samagotchi::Config.reload!(cli_overrides: {})
      end
    end

    before do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return({})
      allow(registry.entries["box"].client).to receive(:list_models)
        .and_return([{ "id" => "gemma-4-26b", "status" => "loaded" }])
      allow(registry.adapter_for(registry.entries["oai"])).to receive(:list_models)
        .and_return([Samagotchi::LLM::ModelInfo.new(id: "qwen-local", context_window: 32_768, supports_tools: nil, raw: {})])
    end

    after { FileUtils.rm_rf([state_home, config_home, custom_home]) }

    it "lists only the named host (the adapter for a chat host, the client for a raw one) and saves it to the store" do
      expect(registry.list_models("box")).to eq(["gemma-4-26b"])
      expect(registry.list_models("oai")).to eq(["qwen-local"])

      expect(Samagotchi::ModelListStore.find("box").ids).to eq(%w[gemma-4-26b])
      expect(Samagotchi::ModelListStore.find("oai").ids).to eq(%w[qwen-local])
    end

    it "asks nothing for a name with no host (nothing is saved), and returns nil when the host fails to list" do
      expect(registry.list_models("nosuch")).to be_nil
      expect(registry.list_models(nil)).to be_nil
      expect(Samagotchi::ModelListStore.find("box")).to be_nil

      allow(registry.entries["box"].client).to receive(:list_models).and_raise("connection refused")
      expect(registry.list_models("box")).to be_nil
      expect(Samagotchi::ModelListStore.find("box")).to be_nil
    end

    it "saves into the registry's own env, not ENV's" do
      own = described_class.new(hosts_config: { "box" => { host: "box.test", port: 8081 } },
                                env: { "XDG_STATE_HOME" => custom_home })
      allow(own.entries["box"].client).to receive(:list_models)
        .and_return([{ "id" => "gemma-4-26b", "status" => "loaded" }])

      own.list_models("box")

      saved = File.join(custom_home, "samagotchi", "model_lists.json")
      expect(File.file?(saved)).to be(true)
      expect(Samagotchi::ModelListStore.find("box", env: { "XDG_STATE_HOME" => custom_home }).ids).to eq(%w[gemma-4-26b])
      expect(Samagotchi::ModelListStore.find("box")).to be_nil
    end
  end

  # What a running Engine and a short-lived command each see of a hosts:
  # edit. chi web's own rebuild on a change is pinned in spec/web/app_spec.rb
  # ("lists a host added…") and spec/web/session_hub_spec.rb.
  describe "hosts: changes" do
    let(:home) { Dir.mktmpdir("hosts-changes") }

    around do |example|
      with_config_home(home) { with_env("SAMAGOTCHI_DEFAULT_MODEL" => nil) { example.run } }
    ensure
      FileUtils.rm_rf(home)
    end

    before do
      require "samagotchi/engine"
      require "samagotchi/self_report"
      allow(Samagotchi::MemoryBundle::SystemBundle).to receive(:ensure!)
      allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
      write_hosts(8081)
    end

    def write_hosts(port)
      path = File.join(home, "samagotchi", "config.yml")
      data = YAML.safe_load_file(path) || {}
      File.write(path, YAML.dump(data.merge("hosts" => { "box" => { "host" => "127.0.0.1", "port" => port } })))
      @writes = (@writes || 0) + 1
      File.utime(Time.now + @writes, Time.now + @writes, path)
    end

    it "leaves an Engine built before the edit on the hosts it started with" do
      engine = Samagotchi::Engine.new(model_name: "box:m")
      write_hosts(9091)

      expect(engine.model_identity.host).to eq("host box, 127.0.0.1:8081")
      expect(Samagotchi::Engine.new(model_name: "box:m").model_identity.host).to eq("host box, 127.0.0.1:9091")
    end

    it "gives chi self's rows the file as it is now" do
      expect(Samagotchi::SelfReport.host_for("box:m", ENV)).to include("127.0.0.1:8081")
      write_hosts(9091)

      expect(Samagotchi::SelfReport.host_for("box:m", ENV)).to include("127.0.0.1:9091")
    end

    describe ".current" do
      it "is one registry while hosts: stay, and a new one after an edit" do
        first = described_class.current
        expect(described_class.current).to be(first)
        expect(first.find_entry("box").port).to eq(8081)

        write_hosts(9091)
        second = described_class.current
        expect(second).not_to be(first)
        expect(second.find_entry("box").port).to eq(9091)
        expect(described_class.current).to be(second)
      end

      it "gives every thread the same one" do
        registries = Array.new(8) { Thread.new { described_class.current } }.map(&:value)

        expect(registries.uniq(&:object_id).size).to eq(1)
      end

      it "is a fresh registry each call for another env, never the shared one" do
        env = ENV.to_h
        one = described_class.current(env: env)

        expect(described_class.current(env: env)).not_to be(one)
        expect(one).not_to be(described_class.current)
        expect(one.env).to be(env)
      end

      it "refuses a client override; a registry of one's own takes it" do
        expect { described_class.current.client_override = double("client") }.to raise_error(described_class::Shared)
        expect(described_class.current.client_override).to be_nil
        expect { described_class.current(env: ENV.to_h).client_override = double("client") }.not_to raise_error
      end
    end

    it "sends an Engine given a registry and a client through that client" do
      stub = double("client")
      given = described_class.new(hosts_config: { "box" => { host: "127.0.0.1", port: 8081 } })
      engine = Samagotchi::Engine.new(host_registry: given, client: stub, model_name: "box:m")

      # Every turn's client is its target's (EffectiveModel#client): the stub,
      # never the host's own.
      expect(given.resolve("box:m").client).to be(stub)
      expect(engine.model_identity.host).to eq("host box, 127.0.0.1:8081")
    end
  end
end
