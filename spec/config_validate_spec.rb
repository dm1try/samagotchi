# frozen_string_literal: true

require "yaml"
require "samagotchi/config"

RSpec.describe "Samagotchi::Config.validate_yaml_sections" do
  def problems(yaml)
    Samagotchi::Config.validate_yaml_sections(YAML.safe_load(yaml))
  end

  it "takes every config-exposed registry entry as written, with no second list to update" do
    data = Samagotchi::Config::ENTRIES.select(&:config_exposed?).each_with_object({}) do |entry, acc|
      *section, leaf = entry.yaml_path
      section.reduce(acc) { |node, seg| node[seg] ||= {} }[leaf] = "x"
    end
    expect(Samagotchi::Config.validate_yaml_sections(data)).to eq([])
  end

  it "says a web.hidden_message_actions that names nothing readable hides nothing" do
    expect(problems("web:\n  hidden_message_actions: [btw, notes/save]\n")).to eq([])
    ["{btw: true}", "7", "[btw, 7]"].each do |value|
      expect(problems("web:\n  hidden_message_actions: #{value}\n"))
        .to eq(["config: 'web.hidden_message_actions' must be a list of bundles (btw), buttons (btw/aside) or all; it hides nothing"])
    end
  end

  it "knows the top-level append_system_prompt: list" do
    expect(problems("append_system_prompt:\n  - CLAUDE.md\nmemories:\n  - notes\n")).to eq([])
  end

  it "knows surfaces: (a thin client's reply_for names) and its entries' keys" do
    expect(problems("surfaces:\n  watch: {formatting: plain, room: one_line, choices: 2, detail: false}\n")).to eq([])
    expect(problems("surfaces:\n  watch: {rooom: short}\n"))
      .to eq(["config: unknown key 'surfaces.watch.rooom' (did you mean 'surfaces.watch.room'?)"])
  end

  it "warns about an unknown key, with a close known key as a suggestion" do
    expect(problems(<<~YAML)).to eq([
      default: {modle: m}
      bogus: 1
      servr: {port: 9}
      port: 8080
    YAML
      "config: unknown key 'default.modle' (did you mean 'default.model'?)",
      "config: unknown key 'bogus'",
      "config: unknown key 'servr' (did you mean 'server'?)",
      "config: unknown key 'port' (did you mean 'server.port' or 'web.port'?)"
    ])
  end

  it "warns about the old default.n_predict (renamed default.max_tokens, no alias)" do
    expect(problems("default: {n_predict: 4096}\n").first).to start_with("config: unknown key 'default.n_predict'")
  end

  it "keeps the free-form maps silent and checks host and model entries against the keys their readers take" do
    expect(problems(<<~YAML)).to eq(["config: unknown key 'hosts.other.hots' (did you mean 'hosts.other.host'?)"])
      hosts:
        box: {url: "http://h:1", api: openai, api_key_env: K, vision: true, first_token_timeout: 0, stream_idle_timeout: 0}
        other: {hots: h}
      models: {Any-Model: {profile: qwen36, vision: false}}
      model_aliases: {small: any-model}
      hooks: {hooks_dir: ~/h, before_turn: [{path: a.rb}]}
      bundles: {known-names: {mode: reject}}
      memories: [a, scope/b]
      guardrails: {enabled: true, rules: [], disable: [x]}
      recap: {host: box, base-url: "http://h/v1"}
    YAML
  end

  it "says when a key can't be set in the file, and when a section isn't a mapping" do
    expect(problems("model: {profile: qwen36}\ndefault: my-model\nrecap: false\nlog:\n")).to eq([
      "config: 'model.profile' can't be set in config.yml; use SAMAGOTCHI_MODEL_PROFILE or --model-profile",
      "config: 'default' must be a mapping of settings; ignored"
    ])
  end

  it "doesn't read a flat env-named key, and suggests the nested key for it (misspelt too)" do
    expect(problems("SAMAGOTCHI_DEFAULT_MODEL: m\nSAMAGOTCHI_DEFALT_MODEL: m\nbackend: openai\n")).to eq([
      "config: unknown key 'SAMAGOTCHI_DEFAULT_MODEL' (did you mean 'default.model'?)",
      "config: unknown key 'SAMAGOTCHI_DEFALT_MODEL' (did you mean 'default.model'?)",
      "config: unknown key 'backend'"
    ])
  end

  it "no longer knows the dead bridge.enable and thinking.preview_lines" do
    expect(Samagotchi::Config.find_by_key("bridge.enable")).to be_nil
    expect(Samagotchi::Config.find_by_key("thinking.preview_lines")).to be_nil
    expect(problems("bridge: {enable: true}\nthinking: {preview_lines: 3}\n")).to eq([
      "config: unknown key 'bridge'", "config: unknown key 'thinking.preview_lines'"
    ])
  end

  # System 1 (docs/guardrails.md "System 1"): config.yml only, like every
  # other guardrails setting.
  it "takes the System 1 settings and warns about a mode it doesn't have" do
    expect(problems("system_one: {host: splash, model: m, timeout_ms: 1200}\n" \
                    "guardrails: {system_one: {mode: audit, rules: [git-push, git-rebase], threshold: 0.9, min_record: 3}}")).to eq([])

    file = { "guardrails" => { "system_one" => { "rules" => %w[git-push git-rebase], "threshold" => "0.9" } } }
    expect(Samagotchi::Config.resolve("guardrails.system_one.rules", file_data: file, env: {})).to eq("git-push|git-rebase")
    expect(Samagotchi::Config.resolve("guardrails.system_one.threshold", file_data: file, env: {})).to eq(0.9)
    expect(Samagotchi::Config.resolve("guardrails.system_one.repo_rules", file_data: file, env: {})).to eq("git-merge")
    expect(Samagotchi::Config.resolve("guardrails.system_one.repo_rules", file_data: { "guardrails" => { "system_one" => { "repo_rules" => [] } } }, env: {}).to_s).to eq("")
    expect(Samagotchi::Config.resolve("system_one.timeout_ms", file_data: {}, env: {})).to eq(2000)

    expect(Samagotchi::Log).to receive(:warn).with(:config, "invalid_value",
                                                   hash_including(echo: /guardrails\.system_one\.mode: "sometimes"/))
    expect(Samagotchi::Config.resolve("guardrails.system_one.mode", file_data: { "guardrails" => { "system_one" => { "mode" => "sometimes" } } }, env: {})).to eq("off")
  end

  it "takes the message approval settings; a word it doesn't know is off" do
    expect(problems("guardrails: {system_one: {message_approval: on, message_approval_threshold: 0.95}}")).to eq([])
    resolve = lambda { |key, settings|
      Samagotchi::Config.resolve("guardrails.system_one.#{key}", file_data: { "guardrails" => { "system_one" => settings } }, env: {})
    }
    expect(resolve.call("message_approval", {})).to eq("off")
    expect(resolve.call("message_approval", { "message_approval" => true })).to eq("on")
    expect(resolve.call("message_approval", { "message_approval" => "audit" })).to eq("audit")
    expect(resolve.call("message_approval_threshold", {})).to eq(0.9)
    allow(Samagotchi::Log).to receive(:warn)
    expect(resolve.call("message_approval", { "message_approval" => "sometimes" })).to eq("off")
  end

  %w[threshold message_approval_threshold].each do |name|
    it "takes a #{name} over 0 and up to 1; any other lets nothing pass, with a warning" do
      key = "guardrails.system_one.#{name}"
      resolve = ->(value) { Samagotchi::Config.resolve(key, file_data: { "guardrails" => { "system_one" => { name => value } } }, env: {}) }
      echoes = []
      allow(Samagotchi::Log).to receive(:warn) { |*, echo:, **| echoes << echo }
      expect([1, 1.0, 0.01, "0.95"].map(&resolve)).to eq([1.0, 1.0, 0.01, 0.95])
      expect(echoes).to be_empty

      bad = [-1, 0, 0.0, 1.01, 90, "high", "", " ", Float::NAN, Float::INFINITY, [], true]
      expect(bad.map(&resolve)).to all(be > 1)
      expect(echoes.size).to eq(bad.size)
      expect(echoes).to all(include(key, "over 0 and up to 1", "no call passes by it"))
    end
  end

  it "warns once per old System 1 key, naming the new one and that nothing is judged until it moves" do
    found = problems("guardrails: {system_one: {mode: on, host: splash, model: m, timeout_ms: 1200}}")
    expect(found).to contain_exactly(
      include("'guardrails.system_one.host': replaced by 'system_one.host'", "nothing is judged or auto-allowed"),
      include("'guardrails.system_one.model': replaced by 'system_one.model'"),
      include("'guardrails.system_one.timeout_ms': replaced by 'system_one.timeout_ms'")
    )
  end

  it "warns that session.shared is gone (chi always runs attached)" do
    expect(problems("session: {shared: false}"))
      .to eq(["config: unknown key 'session.shared': removed: chi always runs attached"])
  end

  describe "system_one.judgments" do
    it "takes a bundle's entries, an unquoted mode: on and off among them" do
      expect(problems("system_one: {judgments: {check-in.progress: {mode: on, host: h, model: m}, b.x: {mode: off}, c.y: {mode: audit}}}")).to eq([])
      expect(problems("system_one: {judgments: ~}")).to eq([])
    end

    it "warns on a key an entry doesn't have, a mode it can't be, and an entry or a section of the wrong shape" do
      expect(problems("system_one: {judgments: {b.x: {modle: on}}}")).to contain_exactly(include("unknown key 'system_one.judgments.b.x.modle'", "system_one.judgments.b.x.mode"))
      expect(problems("system_one: {judgments: {b.x: {mode: sometimes}}}")).to contain_exactly(include("system_one.judgments.b.x.mode must be off, audit or on"))
      expect(problems("system_one: {judgments: {b.x: on}}")).to contain_exactly(include("system_one.judgments.b.x must be a mapping"))
      expect(problems("system_one: {judgments: {b.x: {host: [a]}}}")).to contain_exactly(include("system_one.judgments.b.x.host must be text"))
      expect(problems("system_one: {judgments: on}")).to contain_exactly(include("'system_one.judgments' must be a mapping"))
    end

    it "warns that core's judgments take no settings of their own" do
      %w[approvals.allow toolkit.suggest context.candidate guardrails.x].each do |name|
        expect(problems("system_one: {judgments: {#{name}: {model: other}}}")).to contain_exactly(include("#{name}: core's judgments take no settings"))
      end
    end
  end

  it "takes toolkit suggestion settings at worker start, with audit as the only active behavior" do
    expect(problems("toolkit: {suggest: {mode: audit, threshold: 0.7, defer_turns: 2, defer_tokens: 1200}}")).to eq([])
    file = { "toolkit" => { "suggest" => { "mode" => "on", "threshold" => "0.7" } } }

    expect(Samagotchi::Config.resolve("toolkit.suggest.mode", file_data: file, env: {})).to eq("on")
    expect(Samagotchi::Config.resolve("toolkit.suggest.threshold", file_data: file, env: {})).to eq(0.7)
    expect(Samagotchi::Config.resolve("toolkit.suggest.defer_turns", file_data: {}, env: {})).to eq(3)
    expect(Samagotchi::Config.resolve("toolkit.suggest.defer_tokens", file_data: {}, env: {})).to eq(5000)
  end
end
