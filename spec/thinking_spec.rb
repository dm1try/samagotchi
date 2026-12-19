# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/client"
require "samagotchi/config"
require "samagotchi/host_registry"
require "samagotchi/model_profile"
require "samagotchi/model_lookup"
require "samagotchi/thinking"

# The thinking: level (off|low|medium|high|default): parsing, where it is
# configured and in which order, and what each backend gets for it.
RSpec.describe Samagotchi::Thinking do
  def with_config(text)
    Dir.mktmpdir do |dir|
      config_dir = File.join(dir, "samagotchi")
      FileUtils.mkdir_p(config_dir)
      path = File.join(config_dir, "config.yml")
      File.write(path, text)
      yield path, dir
    end
  end

  def target_for(path, model)
    hosts = Samagotchi::HostConfig.all(env: {}, path: path)
    Samagotchi::HostRegistry.new(hosts_config: hosts, env: {}).resolve(model)
  end

  before { Samagotchi::ConfigFile.reset_warnings! }
  after { Samagotchi::Config.reload!(cli_overrides: {}) }

  describe ".level" do
    it "takes all levels, any case" do
      expect(%w[off minimal low medium high xhigh max default].map { |v| described_class.level(v, "x") })
        .to eq(%i[off minimal low medium high xhigh max default])
      expect(described_class.level("Medium", "x")).to eq(:medium)
    end

    it "reads YAML's unquoted off (false) as off" do
      expect(described_class.level(false, "x")).to eq(:off)
      expect(described_class.level("false", "x")).to eq(:off)
    end

    it "is nil when unset" do
      expect(described_class.level(nil, "x")).to be_nil
    end

    it "warns once about anything else and counts it as unset" do
      expect { expect(described_class.level("med", "models: q")).to be_nil }
        .to output(/models: q: thinking must be one of off, minimal, low, medium, high, xhigh, max, default; ignored/).to_stderr
      expect { described_class.level("med", "models: q") }.not_to output.to_stderr
    end

    it "says `on` isn't a level (YAML's unquoted on is true)" do
      expect { expect(described_class.level(true, "hosts entry 'w'")).to be_nil }
        .to output(/`on` isn't one, `default` leaves it to the model/).to_stderr
    end
  end

  describe "config" do
    it "reads unquoted off in hosts:, models: and thinking.level" do
      with_config(<<~YAML) do |path, dir|
        thinking:
          level: off
        hosts:
          work:
            host: h
            thinking: off
        models:
          qwen:
            thinking: off
      YAML
        expect(Samagotchi::HostConfig.all(env: {}, path: path)["work"].thinking).to eq(:off)
        expect(Samagotchi::ModelSettings.all(env: {}, path: path)["qwen"].thinking).to eq(:off)
        with_env("XDG_CONFIG_HOME" => dir, "SAMAGOTCHI_THINKING_LEVEL" => nil) do
          expect(described_class.global_level(Samagotchi::ModelLookup.for(nil, names: []))).to eq(%i[off file])
        end
      end
    end

    it "keeps config.yml's thinking.level out of the env (there it would outrank the models: and hosts: entries)" do
      with_config("thinking:\n  level: high\n") do |path|
        env = {}
        Samagotchi::ConfigFile.load!(env: env, path: path)

        expect(env).not_to have_key("SAMAGOTCHI_THINKING_LEVEL")
      end
    end

    it "knows thinking as a host and model key (no unknown-key warning)" do
      data = { "thinking" => { "level" => "low" }, "hosts" => { "w" => { "host" => "h", "thinking" => "low" } },
               "models" => { "q" => { "thinking" => "high" } } }
      expect(Samagotchi::Config.validate_yaml_sections(data)).to eq([])
    end
  end

  describe ".resolve" do
    let(:yaml) do
      <<~YAML
        thinking:
          level: high
        hosts:
          work:
            host: h
            thinking: low
          other:
            host: o
        models:
          qwen:
            thinking: off
      YAML
    end

    def resolve(path, dir, model, env: {}, cli: {}, session: nil, how: :resolve)
      with_env({ "XDG_CONFIG_HOME" => dir, "SAMAGOTCHI_THINKING_LEVEL" => nil }.merge(env)) do
        Samagotchi::Config.reload!(cli_overrides: cli)
        models = Samagotchi::ModelSettings.all(env: {}, path: path)
        target = target_for(path, model)
        lookup = Samagotchi::ModelLookup.for(target, names: [target.model, target.bare_model], models: models)
        described_class.public_send(how, lookup, session: session)
      end
    end

    it "takes the session's own level first, over --thinking, the env and the model entry" do
      with_config(yaml) do |path, dir|
        expect(resolve(path, dir, "work:qwen", session: :low)).to eq([:low, "session"])
        expect(resolve(path, dir, "work:qwen", session: :high, cli: { "thinking.level" => "off" })).to eq([:high, "session"])
        expect(resolve(path, dir, "work:qwen", session: :medium, env: { "SAMAGOTCHI_THINKING_LEVEL" => "off" }))
          .to eq([:medium, "session"])
        expect(resolve(path, dir, "work:qwen", env: { "SAMAGOTCHI_THINKING_LEVEL" => "low" }))
          .to eq([:low, "SAMAGOTCHI_THINKING_LEVEL"])
      end
    end

    it "explains the level with its source and the session's own beside it" do
      with_config(yaml) do |path, dir|
        own = resolve(path, dir, "work:qwen", session: :low, how: :explain)
        expect(own.summary).to eq(level: "low", source: "session", own: "low")
        expect(own.label).to eq("low (session)")

        model = resolve(path, dir, "work:qwen", how: :explain)
        expect(model.summary).to eq(level: "off", source: "models: qwen", own: nil)
        expect(model.label).to eq("off (models: qwen)")
      end
      with_config("hosts:\n  other:\n    host: o\n") do |path, dir|
        expect(resolve(path, dir, "other:m", how: :explain).label).to eq("default")
      end
    end

    it "takes the model entry, then the host entry, then thinking.level" do
      with_config(yaml) do |path, dir|
        expect(resolve(path, dir, "work:qwen")).to eq([:off, "models: qwen"])
        expect(resolve(path, dir, "work:other-model")).to eq([:low, "hosts.work"])
        expect(resolve(path, dir, "other:other-model")).to eq([:high, "thinking.level"])
      end
    end

    it "lets --thinking and the env outrank the model and host entries" do
      with_config(yaml) do |path, dir|
        expect(resolve(path, dir, "work:qwen", cli: { "thinking.level" => "medium" })).to eq([:medium, "--thinking"])
        expect(resolve(path, dir, "work:qwen", env: { "SAMAGOTCHI_THINKING_LEVEL" => "default" }))
          .to eq([:default, "SAMAGOTCHI_THINKING_LEVEL"])
      end
    end

    it "is default with nothing set" do
      with_config("hosts:\n  other:\n    host: o\n") do |path, dir|
        expect(resolve(path, dir, "other:m")).to eq([:default, nil])
      end
    end

    it "skips a bad env value (warned) and goes on down the order" do
      with_config(yaml) do |path, dir|
        result = nil
        expect { result = resolve(path, dir, "work:qwen", env: { "SAMAGOTCHI_THINKING_LEVEL" => "on" }) }
          .to output(/SAMAGOTCHI_THINKING_LEVEL: thinking must be one of/).to_stderr
        expect(result).to eq([:off, "models: qwen"])
      end
    end
  end

  describe ".session_level" do
    it "takes off, low, medium and high as symbols or words; default and anything else are none, without a warning" do
      expect([:off, "Low", " medium ", :high].map { |v| described_class.session_level(v) }).to eq(%i[off low medium high])
      expect { expect([:default, "default", "turbo", nil, 3].map { |v| described_class.session_level(v) }).to all(be_nil) }
        .not_to output.to_stderr
    end
  end

  describe ".cache_cost" do
    def target(chat:, remote: false, model: "m")
      Struct.new(:entry, :bare_model).new(Struct.new(:chat?, :remote?).new(chat, remote), model)
    end

    it "is the whole prompt on Gemma (native, or a local chat server), the provider's on a remote chat host, the tail otherwise" do
      expect(described_class.cache_cost(target(chat: false), profile: "qwen36")).to eq(:tail)
      expect(described_class.cache_cost(target(chat: false), profile: "gemma4")).to eq(:full)
      expect(described_class.cache_cost(target(chat: true, model: "google/Gemma-4-26B"), inferred: "gemma4")).to eq(:full)
      expect(described_class.cache_cost(target(chat: true, model: "incoai/Qwen3.6-35B-A3B-Splash"), inferred: "qwen36")).to eq(:tail)
      expect(described_class.cache_cost(target(chat: true, remote: true, model: "google/gemma-4"))).to eq(:provider)
    end
  end

  describe ".chat_fields" do
    it "sends both switches for off, reasoning_effort for an effort, nothing for default" do
      expect(described_class.chat_fields(:off)).to eq(chat_template_kwargs: { enable_thinking: false }, reasoning_effort: "none")
      expect(described_class.chat_fields(:low)).to eq(reasoning_effort: "low")
      expect(described_class.chat_fields(:high)).to eq(reasoning_effort: "high")
      expect(%i[minimal xhigh max].map { |level| described_class.chat_fields(level) })
        .to eq([{ reasoning_effort: "minimal" }, { reasoning_effort: "xhigh" }, { reasoning_effort: "max" }])
      expect(described_class.chat_fields(:default)).to eq({})
    end

    describe ".sent_level" do
      it "chooses the nearest offered effort, breaking ties upward" do
        expect(described_class.sent_level(:medium, %i[max high low])).to eq(:high)
        expect(described_class.sent_level(:high, %i[xhigh medium low])).to eq(:xhigh)
        expect(described_class.sent_level(:xhigh, %i[max high low])).to eq(:max)
        expect(described_class.sent_level(:minimal, %i[low medium high xhigh max])).to eq(:low)
        expect(described_class.sent_level(:medium, %i[high minimal])).to eq(:high)
      end

      it "uses the conservative scale when unknown and passes off and default" do
        expect(%i[minimal low medium high xhigh max off default].map { |level| described_class.sent_level(level, nil) })
          .to eq(%i[low low medium high high high off default])
      end
    end
  end

  describe ".level_silent?" do
    it "treats effort sampling keys as silent even when null, with API-specific Messages fields" do
      expect(described_class.level_silent?(api: :openai, sampling: { reasoning_effort: nil })).to be(true)
      expect(described_class.level_silent?(api: :openai, sampling: {})).to be(false)
      expect(described_class.level_silent?(api: :anthropic, sampling: { reasoning_effort: "high" })).to be(false)
      expect(described_class.level_silent?(api: :anthropic, sampling: { output_config: { effort: nil } })).to be(true)
      expect(described_class.level_silent?(api: :anthropic, sampling: { thinking: { type: "disabled" } })).to be(true)
      expect(described_class.level_silent?(api: :anthropic, sampling: { thinking: { type: "adaptive" } })).to be(false)
    end

    it "uses only the cached props answer to silence efforts a template ignores" do
      props = Samagotchi::Client::ServerProps.new(body: { "chat_template_caps" => { "supports_reasoning_effort" => false } },
                                                  status: :ok)
      expect(described_class.level_silent?(api: :openai, sampling: {}, props: props)).to be(true)
      expect(described_class.level_silent?(api: :openai, sampling: {})).to be(false)
    end
  end

  describe ".model_levels" do
    let(:effective_class) do
      Class.new do
        attr_reader :entry, :client, :bare

        def initialize(api: :openai, sampling: {})
          @entry = Struct.new(:api, :chat?).new(api, true)
          @sampling = sampling
          @bare = "m"
        end

        attr_reader :sampling
      end
    end

    it "drops off and marks always_thinks when the model always thinks" do
      effective = effective_class.new
      answer = described_class::EffortAnswer.new(
        efforts: %i[low high], why: :not_offered, default_effort: :high, mandatory: true
      )

      expect(described_class.model_levels(effective, answer)).to eq(
        levels: %w[low high],
        runs_at: { "minimal" => "low", "medium" => "high", "xhigh" => "high", "max" => "high" },
        why: "not_offered",
        model_default: "high",
        always_thinks: true
      )
    end

    it "drops off for a model that always thinks and lists no efforts" do
      effective = effective_class.new
      answer = described_class::EffortAnswer.new(efforts: nil, why: :unlisted, mandatory: true)

      expect(described_class.model_levels(effective, answer)).to eq(
        levels: %w[low medium high],
        runs_at: { "minimal" => "low", "xhigh" => "high", "max" => "high" },
        why: "unlisted",
        always_thinks: true
      )
    end

    it "drops off on the silent path too when the model always thinks" do
      effective = effective_class.new(sampling: { reasoning_effort: "max" })
      answer = described_class::EffortAnswer.new(efforts: %i[low high], why: :not_offered, mandatory: true)

      expect(described_class.model_levels(effective, answer)).to eq(levels: %w[low high], always_thinks: true)
    end

    it "builds the answer's mandatory from the model info" do
      info = Samagotchi::LLM::ModelInfo.new(
        id: "m", context_window: nil, supports_tools: nil,
        raw: { "reasoning" => { "mandatory" => true } }
      )

      expect(described_class::EffortAnswer.from_model(info).mandatory).to be(true)
      expect(described_class::EffortAnswer.from_model(nil).mandatory).to be(false)
    end

    it "lists offered efforts in scale order and maps unsupported levels to the nearest up" do
      effective = effective_class.new
      answer = described_class::EffortAnswer.new(efforts: %i[max low], why: :not_offered, default_effort: :high)

      expect(described_class.model_levels(effective, answer)).to eq(
        levels: %w[off low max],
        runs_at: { "minimal" => "low", "medium" => "low", "high" => "max", "xhigh" => "max" },
        why: "not_offered",
        model_default: "high"
      )
    end

    it "uses the conservative fallback for unlisted or failed lists and leaves native models out" do
      effective = effective_class.new
      unlisted = described_class::EffortAnswer.new(efforts: nil, why: :unlisted, default_effort: nil)
      expect(described_class.model_levels(effective, unlisted)).to eq(
        levels: %w[off low medium high],
        runs_at: { "minimal" => "low", "xhigh" => "high", "max" => "high" },
        why: "unlisted"
      )
      failed = described_class::EffortAnswer.new(efforts: nil, why: :failed, default_effort: nil)
      expect(described_class.model_levels(effective, failed)).to include(why: "failed")
      native = effective_class.new(api: :native)
      expect(described_class.model_levels(native, unlisted)).to be_nil
    end

    it "keeps the offered levels but omits mappings and defaults when sampling overrides thinking" do
      effective = effective_class.new(sampling: { reasoning_effort: "max" })
      answer = described_class::EffortAnswer.new(efforts: %i[low high], why: :not_offered, default_effort: :high)

      expect(described_class.model_levels(effective, answer)).to eq(levels: %w[off low high])
      expect(described_class.model_levels(effective, nil)).to be_nil
    end

    it "retains an unlisted or failed answer when sampling overrides thinking" do
      effective = effective_class.new(sampling: { reasoning_effort: "max" })

      %i[unlisted failed].each do |why|
        answer = described_class::EffortAnswer.new(efforts: nil, why: why, default_effort: nil)

        expect(described_class.model_levels(effective, answer))
          .to eq(levels: %w[off low medium high], why: why.to_s)
      end
    end

    it "does not promise mappings for a template that ignores efforts at default or off" do
      props = Samagotchi::Client::ServerProps.new(body: { "chat_template_caps" => { "supports_reasoning_effort" => false } },
                                                  status: :ok)
      effective = effective_class.new
      client = double(cached_server_props: props)
      allow(effective).to receive(:client).and_return(client)
      answer = described_class::EffortAnswer.new(efforts: %i[low high], why: :not_offered, default_effort: :high)

      expect(described_class.model_levels(effective, answer)).to eq(levels: %w[off low high])
    end
  end

  describe ".native" do
    let(:qwen) { Samagotchi::ModelProfile.qwen36 }
    let(:gemma) { Samagotchi::ModelProfile.gemma4 }

    it "leaves the Gemma think token out for off, and prefills an empty thought channel" do
      expect(described_class.native(:off, gemma).system_token).to eq("")
      expect(described_class.native(:default, gemma).system_token).to eq("<|think|>\n")
      expect(described_class.native(:off, gemma).prefill).to eq("<|channel>thought\n<channel|>")
      expect(described_class.native(:default, gemma).prefill).to eq("")
    end

    it "prefills an empty thought after the Qwen cue for off" do
      expect(described_class.native(:off, qwen).prefill).to eq("<think>\n\n</think>\n\n")
      expect(described_class.native(:default, qwen).prefill).to eq("")
      expect(described_class.native(:off, qwen).system_token).to eq("")
    end

    it "opens a thought after the Qwen cue at every level but off when the template does" do
      expect(%i[default low medium high].map { |l| described_class.native(l, qwen, opens_thought: true).prefill }).to all(eq("<think>\n"))
      expect(described_class.native(:off, qwen, opens_thought: true).prefill).to eq("<think>\n\n</think>\n\n")
      expect(described_class.native(:default, gemma, opens_thought: true).prefill).to eq("")
      expect(described_class.native(:low, qwen, opens_thought: true).honoured).to be(false)
    end

    it "honours off and default, not an effort" do
      expect(described_class.native(:off, qwen).honoured).to be(true)
      expect(described_class.native(:default, gemma).honoured).to be(true)
      expect(described_class.native(:low, qwen).honoured).to be(false)
      expect(described_class.native(:high, gemma).honoured).to be(false)
      expect(described_class.native(:high, gemma).system_token).to eq("<|think|>\n")
    end
  end

  describe ".opens_thought?" do
    def props(body, status: :ok) = Samagotchi::Client::ServerProps.new(body: body, status: status)
    def fixture(name) = JSON.parse(File.read(File.expand_path("fixtures/llama_cpp/#{name}", __dir__)))

    # Qwen3's: the empty thought with thinking off only; the message loop
    # before it writes a kept thought ('\n<think>\n').
    let(:qwen3_template) do
      "{%- for message in messages %}{{- '<|im_start|>' + message.role + '\\n<think>\\n' + reasoning_content }}{%- endfor %}\n" \
        "{%- if add_generation_prompt %}\n    {{- '<|im_start|>assistant\\n' }}\n    " \
        "{%- if enable_thinking is defined and enable_thinking is false %}\n        {{- '<think>\\n\\n</think>\\n\\n' }}\n    " \
        "{%- endif %}\n{%- endif %}"
    end

    it "is true for a Qwen3.5+ template (Unsloth's Qwen3.6, as llama.cpp's /props has it)" do
      expect(described_class.opens_thought?(props(fixture("props_qwen36_unsloth.json")))).to be(true)
      expect(described_class.opens_thought?(props(fixture("props_ornith.json")))).to be(true)
    end

    it "is false for Qwen3's template, which opens no thought after the cue" do
      expect(described_class.opens_thought?(props({ "chat_template" => qwen3_template }))).to be(false)
    end

    it "is false with no template: a router's own /props, a failed or missing probe" do
      expect(described_class.opens_thought?(props({ "role" => "router", "max_instances" => 4 }))).to be(false)
      expect(described_class.opens_thought?(props(nil, status: :http_error))).to be(false)
      expect(described_class.opens_thought?(nil)).to be(false)
      expect(described_class.opens_thought?(props(fixture("props.json")))).to be(false)
    end
  end
end
