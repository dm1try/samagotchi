# frozen_string_literal: true

require "samagotchi/prompt_warmup"
require "samagotchi/kernel_loop"
require "samagotchi/model_profile"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/memory_index/size"
require "support/test_kernel"
require "tmpdir"

RSpec.describe Samagotchi::PromptWarmup do
  subject(:warmup) { described_class.new }

  let(:client) { instance_double(Samagotchi::Client) }
  let(:gate) { Queue.new }

  def start_held(slot: 1)
    allow(client).to receive(:slot_status).and_return(:idle)
    allow(client).to receive(:warm_up) do
      gate.pop
      Samagotchi::Client::Warmup.new(slot: slot, cache_n: 10, prompt_n: 5, prompt_ms: 7)
    end
    warmup.start(client: client, prompt: "head", model: "m", slot: slot)
  end

  describe "#take_pin" do
    it "pins the next request to the warm-up's slot while it still runs, then never again" do
      start_held(slot: 2)

      expect(warmup.take_pin(client)).to eq(2)
      expect(warmup.take_pin(client)).to be_nil
      gate << :go
      warmup.wait(2)
    end

    it "pins nothing once the warm-up is done: the server finds the state itself" do
      start_held(slot: 2)
      gate << :go
      warmup.wait(2)

      expect(warmup.take_pin(client)).to be_nil
    end

    it "pins nothing for another host's client, and forgets the warm-up" do
      start_held(slot: 2)
      other = instance_double(Samagotchi::Client)

      expect(warmup.take_pin(other)).to be_nil
      expect(warmup.take_pin(client)).to be_nil
      gate << :go
      warmup.wait(2)
    end

    it "pins nothing for a warm-up sent without a slot" do
      start_held(slot: nil)

      expect(warmup.take_pin(client)).to be_nil
      gate << :go
      warmup.wait(2)
    end

    it "pins nothing when no warm-up ran" do
      expect(warmup.take_pin(client)).to be_nil
    end
  end

  describe "a slot busy with another request (a delegate child's generation)" do
    it "is not warmed up, and the next request is not pinned behind it" do
      allow(client).to receive(:slot_status).with(2, model: "m").and_return(:busy)
      allow(client).to receive(:warm_up)
      allow(Samagotchi::Log).to receive(:info)

      warmup.start(client: client, prompt: "head", model: "m", slot: 2)
      expect(warmup.take_pin(client)).to be_nil
      warmup.wait(2)

      expect(client).not_to have_received(:warm_up)
      expect(Samagotchi::Log).to have_received(:info).with(:model, "warmup_skipped", slot: 2, why: "slot busy")
    end

    it "is warmed up when /slots can't say (nil) or the slot is idle" do
      [nil, :idle].each do |status|
        allow(client).to receive(:slot_status).and_return(status)
        allow(client).to receive(:warm_up).and_return(nil)

        warmup.start(client: client, prompt: "head", model: "m", slot: 2)
        warmup.wait(2)
      end

      expect(client).to have_received(:warm_up).twice
    end

    it "asks nothing for a warm-up without a slot" do
      allow(client).to receive(:slot_status)
      allow(client).to receive(:warm_up).and_return(nil)

      warmup.start(client: client, prompt: "head", model: "m", slot: nil)
      warmup.wait(2)

      expect(client).not_to have_received(:slot_status)
      expect(client).to have_received(:warm_up)
    end
  end

  describe "#stop" do
    it "ends a warm-up still running, pins nothing after, and starts none" do
      entered = Queue.new
      allow(client).to receive(:slot_status).and_return(:idle)
      allow(client).to receive(:warm_up) do
        entered << true
        gate.pop
      end
      warmup.start(client: client, prompt: "head", model: "m", slot: 2)
      expect(entered.pop(timeout: 2)).to be(true)

      warmup.stop

      expect(warmup.running?).to be(false)
      expect(warmup.take_pin(client)).to be_nil
      expect(warmup.start(client: client, prompt: "head", model: "m", slot: 2)).to be_nil
      expect(client).to have_received(:warm_up).once
    end

    it "does nothing when no warm-up runs" do
      expect(warmup.stop).to be_nil
    end
  end

  it "logs a failed warm-up and never raises" do
    allow(client).to receive(:slot_status).and_return(nil)
    allow(client).to receive(:warm_up).and_raise(Errno::ECONNREFUSED)
    allow(Samagotchi::Log).to receive(:warn)

    warmup.start(client: client, prompt: "head", model: "m", slot: 0)
    warmup.wait(2)

    expect(Samagotchi::Log).to have_received(:warn).with(:model, "warmup_failed", hash_including(error: "Errno::ECONNREFUSED"))
  end

  describe ".enabled?" do
    it "is on by default (auto) and off for off, false, no or 0" do
      expect(with_env("SAMAGOTCHI_CACHE_WARMUP" => nil) { described_class.enabled? }).to be(true)
      expect(with_env("SAMAGOTCHI_CACHE_WARMUP" => "auto") { described_class.enabled? }).to be(true)
      %w[off OFF false no 0].each do |value|
        expect(with_env("SAMAGOTCHI_CACHE_WARMUP" => value) { described_class.enabled? }).to be(false)
      end
    end

    it "reads an unquoted on/off in the config file: YAML's true is auto, false is off, and neither warns" do
      Dir.mktmpdir("chi-warmup-config") do |dir|
        FileUtils.mkdir_p(File.join(dir, "samagotchi"))
        %w[on off].each do |word|
          File.write(File.join(dir, "samagotchi", "config.yml"), "cache:\n  warmup: #{word}\n")
          with_config_home(dir) do
            with_env("SAMAGOTCHI_CACHE_WARMUP" => nil) do
              expect(described_class.enabled?).to be(word == "on")
            end
          end
        end
      end
    end
  end
end

RSpec.describe Samagotchi::KernelLoop, "turn-end warm-up" do
  let(:client) { instance_double(Samagotchi::Client) }
  let(:requests) { [] }

  def kernel_for(profile)
    described_class.new(client: client, profile: profile)
  end

  def script(*responses, slot: nil)
    allow(client).to receive(:complete) do |prompt, on_chunk: nil, **kwargs|
      requests << kwargs.merge(prompt: prompt)
      text = responses.length > 1 ? responses.shift : responses.first
      payload = { "content" => text }
      payload["id_slot"] = slot if slot
      on_chunk&.call(content: text, payload: payload)
      text
    end
  end

  [Samagotchi::ModelProfile.qwen36, Samagotchi::ModelProfile.gemma4].each do |profile|
    it "formats the next turn's prompt up to its user message (#{profile.name})" do
      kernel = kernel_for(profile)
      script("Hello there")
      first = kernel.run([{ role: "system", content: "base" }, { role: "user", content: "hi" }])

      warm, images = kernel.warmup_prompt(first.conversation)
      kernel.run(first.conversation + [{ role: "user", content: "next" }])
      next_prompt = requests.last[:prompt]

      expect(images).to eq([])
      expect(next_prompt).to start_with(warm)
      opener = profile.uses_role_prefixes? ? profile.user_prefix : "#{profile.turn_start}user\n"
      expect(next_prompt.delete_prefix(warm)).to start_with("#{opener}next")
    end
  end

  it "strips the last answer's thinking, as the next turn does" do
    kernel = kernel_for(Samagotchi::ModelProfile.qwen36)
    script("<think>\nponder\n</think>\n\nAnswer")
    first = kernel.run([{ role: "system", content: "base" }, { role: "user", content: "hi" }])

    warm, = kernel.warmup_prompt(first.conversation)

    expect(warm).not_to include("ponder")
    expect(warm).to end_with("Answer<|im_end|>\n")
  end

  it "remembers the slot the last request streamed from" do
    kernel = kernel_for(Samagotchi::ModelProfile.qwen36)
    script("ok", slot: 3)

    kernel.run([{ role: "user", content: "hi" }])

    expect(kernel.last_slot).to eq(3)
  end

  it "pins only the first request of a turn, to the slot the warm-up pins" do
    kernel = kernel_for(Samagotchi::ModelProfile.qwen36)
    warmup = instance_double(Samagotchi::PromptWarmup)
    allow(warmup).to receive(:take_pin).with(client).and_return(1, nil)
    attach_services(kernel.tool_host, warmup: warmup)
    tool_call = "<tool_call>\n<function=read>\n<parameter=path>\nnope.txt\n</parameter>\n</function>\n</tool_call>"
    script(tool_call, "done")

    kernel.run([{ role: "user", content: "hi" }])

    expect(requests.map { |request| request[:slot] }).to eq([1, nil])
  end
end

# The warm-up builds the next turn's prompt but sends nothing as the
# session's: after a reset during the turn (a plugin's prompt_changed!, a
# /stats), its rebuild must not overwrite the parts, notes and memory index
# the turn's own prompt recorded.
RSpec.describe Samagotchi::Engine, "turn-end warm-up records nothing", :warmup do
  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Ornith") do
      Dir.mktmpdir("chi-state") do |dir|
        @state_dir = dir
        example.run
      end
    end
  end

  let(:warmups) { Queue.new }
  let(:client) do
    test_client.tap do |c|
      allow(c).to receive(:warm_up) do |prompt, **kwargs|
        warmups << prompt
        Samagotchi::Client::Warmup.new(slot: kwargs[:slot], cache_n: 1, prompt_n: 1, prompt_ms: 1)
      end
    end
  end
  let(:kernel) { test_kernel(client: client, profile: Samagotchi::ModelProfile.qwen36) }
  let(:engine) do
    described_class.new(client: client, kernel: kernel, profile: "qwen36").tap { |e| e.session_state_dir = @state_dir }
  end
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "Ornith", working_directory: Dir.pwd) }

  it "leaves the session's parts, notes and memory index as the turn's after a reset during the turn" do
    index = "- **short** · system\n"
    allow(Samagotchi::Tools::MemoryRead).to receive(:call) { |name, **| name.to_s.empty? ? index : "" }
    metrics = engine.instance_variable_get(:@metrics)
    allow(client).to receive(:complete) do |_prompt, on_chunk: nil, **|
      # Mid-turn: the prompt is dropped and the sources change.
      engine.instance_variable_get(:@prompt_builder).reset!
      index = "- **a much longer index line than before** · system\n"
      on_chunk&.call(content: "Answer", payload: { "content" => "Answer", "id_slot" => 2 })
      "Answer"
    end

    engine.run_turn(session, "hi")
    engine.prompt_warmup.wait(2)

    expect(warmups.size).to eq(1)
    expect(warmups.pop).to include("a much longer index line")
    indexes = session.prompt_parts.select { |part| part.kind == "indexes" }
    expect(indexes.map(&:chars)).to include("System memories:\n- **short** · system\n".length)
    size = ->(text) { Samagotchi::MemoryIndex::Size.of_text(:system, text, chars_per_token: Samagotchi::MemoryIndex::Size.chars_per_token).figures }
    expect(metrics.instance_variable_get(:@memory_index)[:system]).to eq(size.call("- **short** · system\n"))
    expect(size.call(index)).not_to eq(size.call("- **short** · system\n"))
  end
end
