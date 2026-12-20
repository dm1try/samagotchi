# frozen_string_literal: true

require "spec_helper"
require "samagotchi/llm/model_listing"

RSpec.describe Samagotchi::LLM::ModelListing do
  def model_info(raw)
    Samagotchi::LLM::ModelInfo.new(id: "m", context_window: nil, supports_tools: nil, raw: raw)
  end

  describe "model efforts" do
    it "reads OpenRouter's reasoning.mandatory as always thinking, only when it is true" do
      expect(model_info("reasoning" => { "mandatory" => true }).thinking_mandatory).to be(true)
      expect(model_info("reasoning" => { "mandatory" => false }).thinking_mandatory).to be(false)
      expect(model_info("reasoning" => { "mandatory" => "true" }).thinking_mandatory).to be(false)
      expect(model_info("reasoning" => {}).thinking_mandatory).to be(false)
      expect(model_info("architecture" => {}).thinking_mandatory).to be(false)
      expect(model_info({}).thinking_mandatory).to be(false)
    end

    it "reads OpenRouter and Splash lists, filtering and ordering known efforts" do
      router = { "reasoning" => { "mandatory" => false, "default_enabled" => true,
                                  "supported_efforts" => %w[max high low none mystery], "default_effort" => "high" } }
      splash = { "reasoning" => { "thinks" => true, "efforts" => %w[minimal low medium high xhigh], "default" => "high" } }
      expect(model_info(router).efforts).to eq(%i[low high max])
      expect(model_info(splash).efforts).to eq(%i[minimal low medium high xhigh])
      expect(model_info("reasoning" => { "supported_efforts" => ["none"] }).efforts).to be_nil
      expect(model_info("reasoning" => { "supported_efforts" => nil }).efforts).to be_nil
      expect(model_info({}).efforts).to be_nil
    end

    it "reads supported OpenRouter and Splash defaults, unless the default is disabled" do
      expect(model_info("reasoning" => { "default_effort" => "high" }).default_effort).to eq(:high)
      expect(model_info("reasoning" => { "default" => "minimal" }).default_effort).to eq(:minimal)
      expect(model_info("reasoning" => { "default_effort" => "none" }).default_effort).to be_nil
      expect(model_info("reasoning" => { "default_effort" => "high", "default_enabled" => false }).default_effort).to be_nil
      expect(model_info({}).default_effort).to be_nil
    end

    it "reads adaptive Messages capabilities and recognizes budget-only thinking" do
      capabilities = { "thinking" => { "types" => { "adaptive" => { "supported" => true } } },
                       "effort" => { "supported" => true, "low" => { "supported" => true },
                                     "medium" => { "supported" => false }, "high" => { "supported" => true },
                                     "xhigh" => nil, "max" => { "supported" => true } } }
      expect(model_info("capabilities" => capabilities).efforts).to eq(%i[low high max])
      capabilities["thinking"]["types"] = { "adaptive" => { "supported" => false }, "enabled" => { "supported" => true } }
      expect(model_info("capabilities" => capabilities).efforts).to eq(%i[minimal low medium high xhigh max])
    end

    it "never lists models when looking up efforts" do
      adapter_class = Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(300)
        def list_models = raise("unexpected GET")
      end
      adapter = adapter_class.new
      expect(adapter.efforts(model: "m")).to be_nil
      adapter.store_models!([model_info("reasoning" => { "efforts" => %w[high low] })])
      expect(adapter.efforts(model: "M")).to eq(%i[low high])
      expect(adapter.efforts(model: "m:nitro")).to be_nil
    end

    it "prefers exact model ids over earlier case-insensitive matches for every list reader" do
      adapter_class = Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(300)
      end
      adapter = adapter_class.new
      upper = Samagotchi::LLM::ModelInfo.new(id: "M", context_window: 100, supports_tools: nil,
                                             raw: { "reasoning" => { "efforts" => ["low"] } })
      lower = Samagotchi::LLM::ModelInfo.new(id: "m", context_window: 200, supports_tools: nil,
                                             raw: { "reasoning" => { "efforts" => ["max"], "default" => "max" } })
      adapter.store_models!([upper, lower])

      expect(adapter.efforts(model: "m")).to eq([:max])
      expect(adapter.context_window(model: "m")).to eq(200)
      expect(adapter.settle_efforts("m", server: false)).to have_attributes(efforts: [:max], default_effort: :max)
    end

    it "keeps a successful fresh answer per model, including an unknown one" do
      adapter_class = Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(300)
      end
      adapter = adapter_class.new
      adapter.store_models!([model_info("reasoning" => { "efforts" => %w[low max] })])
      expect(adapter.settle_efforts("m", server: false).efforts).to eq(%i[low max])
      expect(adapter.settle_efforts("missing", server: false).why).to eq(:unlisted)
      adapter.store_models!([model_info("reasoning" => { "efforts" => ["high"] })])
      expect(adapter.settle_efforts("m", server: false).efforts).to eq(%i[low max])
      expect(adapter.settle_efforts("missing", server: false).why).to eq(:unlisted)
    end

    it "does not keep a failed read, but pins unknown for a server window" do
      adapter_class = Class.new do
        include Samagotchi::LLM::ModelListing

        def initialize = init_model_listing(300)
      end
      adapter = adapter_class.new
      expect(adapter.settle_efforts("m", server: false).why).to eq(:failed)
      expect(adapter.settled_efforts("m")).to be_nil
      expect(adapter.settle_efforts("local", server: true).why).to eq(:unlisted)
      adapter.store_models!([model_info("reasoning" => { "efforts" => ["max"] })])
      expect(adapter.settle_efforts("m", server: false).efforts).to eq([:max])
      expect(adapter.settle_efforts("local", server: false).efforts).to be_nil
    end
  end

  it "expires bounded-probe backoff independently of the permanent failure flag" do
    adapter_class = Class.new do
      include Samagotchi::LLM::ModelListing

      def initialize = init_model_listing(300)
    end
    adapter = adapter_class.new
    now = 10.0
    allow(adapter).to receive(:monotonic) { now }

    expect(adapter.model_list_probe_needed?).to be(true)
    adapter.record_model_list_failure!
    expect(adapter.model_list_probe_needed?).to be(false)
    expect(adapter.list_failed?).to be(true)

    now += 59
    expect(adapter.model_list_probe_needed?).to be(false)
    now += 2
    expect(adapter.model_list_probe_needed?).to be(true)
    expect(adapter.list_failed?).to be(true)

    adapter.store_models!([model_info({})])
    expect(adapter.model_list_probe_needed?).to be(false)
  end

  it "backs off after a failed list without caching it, then retries after the backoff" do
    fetches = 0
    adapter_class = Class.new do
      include Samagotchi::LLM::ModelListing

      def initialize(models_ttl:, &fetch)
        @host_name = "box"
        @base_url = "https://example.test"
        @fetch = fetch
        init_model_listing(models_ttl)
      end

      def list_models = @fetch.call
    end
    adapter = adapter_class.new(models_ttl: 300) do
      fetches += 1
      raise IOError, "down" if fetches == 1

      [Samagotchi::LLM::ModelInfo.new(id: "m", context_window: 4096, supports_tools: nil, raw: {})]
    end
    now = 10.0
    allow(adapter).to receive(:monotonic) { now }

    expect(adapter.list_failed?).to be(false)
    expect(adapter.context_window(model: "m")).to be_nil
    expect(adapter.list_failed?).to be(true)
    now += 59
    expect(adapter.image_input(model: "m")).to be_nil
    expect(fetches).to eq(1)
    expect(adapter.instance_variable_get(:@models)).to be_nil
    expect(adapter.instance_variable_get(:@models_at)).to be_nil

    now += 2
    expect(adapter.context_window(model: "m")).to eq(4096)
    expect(adapter.list_failed?).to be(false)
    expect(fetches).to eq(2)
  end
end
