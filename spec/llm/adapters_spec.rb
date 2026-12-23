# frozen_string_literal: true

require "samagotchi/llm/adapters"
require "samagotchi/host_registry"

RSpec.describe Samagotchi::LLM::Adapters do
  let(:registry) do
    Samagotchi::HostRegistry.new(hosts_config: {
      "oai" => { host: "10.0.0.5", port: 8082, api: "openai" },
      "msg" => { host: "box.lan", port: 8082, scheme: "http", api: :anthropic, url: "http://box.lan:8082/v1/" },
      "msg2" => { host: "gw.example.test", port: 443, scheme: "https", api: :anthropic, url: "https://gw.example.test/llm" },
      "raw" => { host: "localhost", port: 8080 }
    }, env: {})
  end

  it "maps each chat-loop api to its adapter class" do
    expect(described_class::BY_API).to eq(openai: Samagotchi::LLM::OpenAIChat, anthropic: Samagotchi::LLM::AnthropicMessages)
    expect(described_class.chat_api?(:openai)).to be(true)
    expect(described_class.chat_api?("anthropic")).to be(true)
    expect(described_class.chat_api?("openai")).to be(true)
    expect(described_class.chat_api?(nil)).to be(false)
    expect(described_class.chat_api?(:raw)).to be(false)
  end

  it "builds a host entry's adapter from its api, url, key and options" do
    adapter = described_class.for(registry.entries["oai"], models_ttl: 5, first_token_timeout: 7, stream_idle_timeout: 9)

    expect(adapter).to be_a(Samagotchi::LLM::OpenAIChat)
    expect(adapter.base_url).to eq("http://10.0.0.5:8082/v1")
    expect(adapter.host_name).to eq("oai")
    expect(adapter.models_ttl).to eq(5)
    expect(adapter.first_token_timeout).to eq(7)
    expect(adapter.stream_idle_timeout).to eq(9)
  end

  it "builds a Messages host's adapter from its API root, key and auth" do
    registry.entries["msg2"].api_key_env = "GW_KEY"
    registry.entries["msg2"].auth = :bearer
    adapter = described_class.for(registry.entries["msg2"], models_ttl: 5)

    expect(adapter).to be_a(Samagotchi::LLM::AnthropicMessages)
    expect([adapter.base_url, adapter.host_name, adapter.api_key_env]).to eq(["https://gw.example.test/llm", "msg2", "GW_KEY"])
    expect(adapter.remote?).to be(true)
    expect(adapter.instance_variable_get(:@http).instance_variable_get(:@api_key).scheme).to eq(:bearer)
  end

  it "loads tools and takes tool changes on the Messages wire only" do
    openai, messages = %w[oai msg].map { |name| described_class.for(registry.entries[name]) }

    expect([openai.loads_tools?("m"), openai.tool_changes?("m")]).to eq([false, false])
    expect([messages.loads_tools?("m"), messages.tool_changes?("m")]).to eq([true, true])
  end

  it "refuses an entry whose api has no chat adapter" do
    expect { described_class.for(registry.entries["raw"]) }.to raise_error(ArgumentError, /no chat adapter/)
  end

  it "builds an adapter by api from a base url, a name and a key (a side request's)" do
    adapter = described_class.build(api: :openai, base_url: "http://x.test/v1", host_name: "recap", api_key_env: "X_KEY",
                                    stream: false, retries: false)

    expect(adapter).to be_a(Samagotchi::LLM::OpenAIChat)
    expect([adapter.base_url, adapter.host_name, adapter.api_key_env]).to eq(["http://x.test/v1", "recap", "X_KEY"])
    expect { described_class.build(api: :raw, base_url: "http://x", host_name: "h") }.to raise_error(ArgumentError)
  end

  describe "the host entry" do
    it "is a chat host when its api is one of the adapters'" do
      expect(registry.entries["oai"].chat?).to be(true)
      expect(registry.entries["msg"].chat?).to be(true)
      expect(registry.entries["raw"].chat?).to be(false)
    end

    it "names the API base its adapter talks to (the OpenAI base for api: openai)" do
      expect(registry.entries["oai"].api_base_url).to eq("http://10.0.0.5:8082/v1")
      expect(registry.entries["oai"].api_base_url).to eq(registry.entries["oai"].openai_base_url)
    end

    it "sends the key in the api's header unless auth: says, the raw-prompt client's probes too" do
      entries = Samagotchi::HostRegistry.new(hosts_config: {
        "msg" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K" },
        "msgb" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K", auth: :bearer },
        "fw" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K", dialect: "fireworks" },
        "fwk" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K", dialect: "fireworks", auth: :x_api_key },
        "oai" => { host: "box.lan", port: 8081, api: :openai, api_key_env: "K" }
      }, env: {}).entries
      schemes = entries.transform_values do |entry|
        [entry.auth_scheme, entry.client.instance_variable_get(:@http).instance_variable_get(:@api_key).scheme]
      end

      expect(schemes).to eq("msg" => %i[x_api_key x_api_key], "msgb" => %i[bearer bearer], "fw" => %i[bearer bearer],
                            "fwk" => %i[x_api_key x_api_key], "oai" => %i[bearer bearer])
    end

    it "builds a fireworks host's Messages adapter with its dialect (Bearer unless auth: says)" do
      entries = Samagotchi::HostRegistry.new(hosts_config: {
        "fw" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K", dialect: "fireworks" },
        "msg" => { host: "box.lan", port: 8082, api: :anthropic, api_key_env: "K" }
      }, env: {}).entries
      fw = described_class.for(entries["fw"])
      msg = described_class.for(entries["msg"])

      expect([fw.dialect, msg.dialect]).to eq([Samagotchi::LLM::Dialect::FIREWORKS, Samagotchi::LLM::Dialect::STANDARD])
      expect(fw.instance_variable_get(:@http).instance_variable_get(:@api_key).scheme).to eq(:bearer)
    end

    it "names the API root without /v1 for api: anthropic (a url ending in /v1 loses it)" do
      expect(registry.entries["msg"].api_base_url).to eq("http://box.lan:8082")
      expect(registry.entries["msg2"].api_base_url).to eq("https://gw.example.test/llm")
    end
  end

  it "is what HostRegistry#adapter_for builds through" do
    allow(described_class).to receive(:for).and_call_original

    registry.adapter_for(registry.entries["oai"])

    expect(described_class).to have_received(:for).with(registry.entries["oai"], models_ttl: 60, first_token_timeout: nil,
                                                                stream_idle_timeout: nil)
  end
end
