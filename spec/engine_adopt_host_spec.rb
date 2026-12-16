# frozen_string_literal: true

require "tmpdir"
require "yaml"
require "samagotchi/engine"

# A running worker takes in a host config.yml has since it started
# (HostRegistry#adopt, Engine#switch_model! / #model_switch_ref).
RSpec.describe "Adopting a host added to config.yml" do
  around do |example|
    Dir.mktmpdir("chi-adopt") do |dir|
      @config_dir = dir
      with_config_home(dir) { example.run }
    end
  end

  before do
    allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
    write_hosts({ "a" => { "host" => "a.test", "port" => 1111 } })
  end

  let(:registry) { Samagotchi::HostRegistry.new }
  let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "a:one") }

  def write_hosts(hosts, aliases: {})
    path = File.join(@config_dir, "samagotchi", "config.yml")
    data = YAML.safe_load_file(path) || {}
    File.write(path, YAML.dump(data.merge("hosts" => hosts, "model_aliases" => aliases)))
    File.utime(Time.now + 5, Time.now + 5, path)
  end

  def add_host_b(**more)
    write_hosts({ "a" => { "host" => "a.test", "port" => 1111 }, "b" => { "host" => "b.test", "port" => 2222 } }.merge(more),
                aliases: { "bee" => "b:org/x", "plain" => "b:x" })
  end

  describe "#adopt" do
    it "builds the entry like #initialize and drops the model index and list cache" do
      registry
      add_host_b

      expect(registry.adopt("B")).to be(true)
      expect(registry.entries.keys).to eq(%w[a b])
      expect(registry.entries["b"].port).to eq(2222)
      expect(registry.resolve("b:x").entry.name).to eq("b")
      expect(registry.cached_results).to be_nil
    end

    it "leaves a host it has as it is, changed in config or not, and a host config lacks" do
      registry
      write_hosts({ "a" => { "host" => "moved.test", "port" => 9999 } })
      before = registry.entries["a"]

      expect(registry.adopt("a")).to be(false)
      expect(registry.adopt("nowhere")).to be(false)
      expect(registry.entries["a"]).to be(before)
      expect(registry.entries["a"].host).to eq("a.test")
    end

    it "puts the host in a new hash, so a thread iterating the old one is not disturbed" do
      registry
      add_host_b
      old = registry.entries
      names = []
      iterating = old.each_key
      names << iterating.next

      registry.adopt("b")

      expect { names << iterating.next }.to raise_error(StopIteration)
      expect(old.keys).to eq(%w[a])
      expect(registry.entries).not_to be(old)
    end
  end

  describe "the switch and its ask" do
    it "switches to a host added since the worker started, by full name and by alias, with and without a slash" do
      engine
      add_host_b

      expect(engine.model_switch_ref("b:x")).to eq("b:x")
      expect(engine.switch_model!("b:org/x")).to eq("b:org/x")
      expect(engine.switch_model!("plain")).to eq("b:x")
      expect(engine.switch_model!("bee")).to eq("b:org/x")
      expect(registry.entries.keys).to eq(%w[a b])
    end

    it "asks with the resolved ref of an alias to a new host" do
      engine
      add_host_b

      expect(engine.model_switch_ref("bee")).to eq("b:org/x")
    end

    it "keeps today's words for a host config.yml doesn't have either" do
      engine

      expect { engine.switch_model!("openrouter:x") }
        .to raise_error(Samagotchi::ModelProfile::UnknownHost,
                        "unknown host 'openrouter' in model 'openrouter:x'; the configured hosts are a")
      expect { engine.model_switch_ref("openrouter:org/x") }
        .to raise_error(Samagotchi::ModelProfile::UnknownHost, /unknown host 'openrouter'/)
      expect(registry.entries.keys).to eq(%w[a])
    end
  end
end
