# frozen_string_literal: true

require "tmpdir"
require "samagotchi/hooks"
require "samagotchi/guardrails"

RSpec.describe Samagotchi::Hooks::Registry do
  describe "#register" do
    it "stores a hook under the given name" do
      subject.register(:test_hook) {}
      expect(subject.size).to eq(1)
    end

    it "raises for non-Symbol names" do
      expect { subject.register("not_a_symbol") {} }.to raise_error(ArgumentError, /hook name must be a Symbol/)
    end

    it "raises when no block is given" do
      expect { subject.register(:missing_block) }.to raise_error(ArgumentError, /hook block is required/)
    end

    it "overwrites an existing hook with the same name" do
      order = []
      subject.register(:dup) { order << 1 }
      subject.register(:dup) { order << 2 }
      # Now supports multiple hooks per name, so size should be 2
      expect(subject.size).to eq(2)
      subject.fire(:dup, {})
      expect(order).to eq([1, 2])
    end
  end

  describe "#fire" do
    it "calls all registered hooks with the event hash" do
      received = nil
      subject.register(:before_turn) { |event| received = event }
      event = { type: :before_turn }
      subject.fire(:before_turn, event)
      expect(received).to eq(event)
      expect(received.object_id).to eq(event.object_id) # same object by reference
    end

    it "mutates are visible (the event hash is passed by reference)" do
      subject.register(:test) { |e| e[:mutated] = true }
      event = { type: :test }
      subject.fire(:test, event)
      expect(event[:mutated]).to be true
    end

    it "skips unregistered hook names silently" do
      expect { subject.fire(:nonexistent, { type: :x }) }.not_to raise_error
    end

    it "isolates errors: a failing hook does not crash the registry" do
      subject.register(:boom) { raise StandardError, "oops" }
      expect { subject.fire(:boom, { raise: true }) }.not_to raise_error
    end

    it "logs a raising hook and still runs the hooks after it" do
      ran = []
      subject.register(:boom) { raise StandardError, "oops" }
      subject.register(:boom) { ran << :after }
      expect(Samagotchi::Log).to receive(:exception).with(:hooks, "hook_failed", an_instance_of(StandardError), any_args)
      subject.fire(:boom, { type: :boom })
      expect(ran).to eq([:after])
    end

    it "only fires hooks that match the requested name" do
      values = []
      subject.register(:before_turn) { values << :before_turn }
      subject.register(:after_turn) { values << :after_turn }
      subject.fire(:before_turn, { type: :before_turn })
      expect(values).to eq([:before_turn])
    end
  end

  describe "#unregister" do
    it "removes a hook and returns true" do
      subject.register(:to_remove) {}
      expect(subject.unregister(:to_remove)).to be true
      expect(subject.size).to eq(0)
    end

    it "returns false when hook does not exist" do
      expect(subject.unregister(:ghost)).to be false
      expect(subject.size).to eq(0)
    end
  end

  describe "#clear_all" do
    it "removes all hooks" do
      subject.register(:a) {}
      subject.register(:b) {}
      subject.clear_all
      expect(subject.size).to eq(0)
    end

    it "spares persistent (config.yml) hooks" do
      calls = []
      subject.register_persistent(:a) { calls << :persistent }
      subject.register(:a) { calls << :turn }
      subject.clear_all
      subject.fire(:a, {})
      expect(calls).to eq([:persistent])
    end
  end

  describe "#register_persistent" do
    it "fires before turn-scoped hooks and can be unregistered by name" do
      calls = []
      subject.register(:a) { calls << :turn }
      subject.register_persistent(:a) { calls << :persistent }
      subject.fire(:a, {})
      expect(calls).to eq(%i[persistent turn])

      expect(subject.unregister(:a)).to be true
      expect(subject.size).to eq(0)
    end
  end
end

RSpec.describe Samagotchi::Hooks::Registry, "the hook runtime on the event" do
  it "labels each proc before it runs: bundle file, config label, turn hook" do
    labels = []
    subject.register_bundle("known-names", :before_turn, hook_name: "known_names.rb") { |e| labels << e[:hook] }
    subject.register_persistent(:before_turn, label: "audit.rb (config)") { |e| labels << e[:hook] }
    subject.register_persistent(:before_turn) { |e| labels << e[:hook] }
    subject.register(:before_turn) { |e| labels << e[:hook] }
    subject.fire(:before_turn, { type: :before_turn })
    expect(labels).to eq(["known_names.rb (bundle known-names)", "audit.rb (config)", "config hook", "turn hook"])
  end

  it "labels the procs of fire_each too" do
    labels = []
    subject.register_bundle("b", :before_tool_call, hook_name: "g.rb") { |e| labels << e[:hook] }
    subject.register(:before_tool_call) { |e| labels << e[:hook] }
    subject.fire_each(:before_tool_call, { type: :before_tool_call }) {}
    expect(labels).to eq(["g.rb (bundle b)", "turn hook"])
  end

  it "gives every hook notify, ask_user and stop_turn, and keeps the fire site's keys" do
    seen = nil
    subject.register(:before_turn) { |e| seen = e }
    event = { type: :before_turn, messages: [] }
    subject.fire(:before_turn, event)
    expect(seen.object_id).to eq(event.object_id)
    expect(event).to include(type: :before_turn, messages: [])
    expect(%i[notify ask_user stop_turn].map { |k| event[k] }).to all(respond_to(:call))
  end

  it "does not add the runtime to an event nobody listens to" do
    event = { type: :nothing }
    subject.fire(:nothing, event)
    expect(event).to eq({ type: :nothing })
  end

  it "makes the helpers no-ops without a runtime: notify nil, ask_user nil, stop_turn false" do
    results = {}
    subject.register(:before_turn) do |e|
      results[:notify] = e[:notify].call("hi")
      results[:ask] = e[:ask_user].call(question: "q", options: %w[a b])
      results[:stop] = e[:stop_turn].call("why")
    end
    subject.fire(:before_turn, { type: :before_turn })
    expect(results).to eq(notify: nil, ask: nil, stop: false)
  end

  describe "with a runtime" do
    let(:calls) { [] }
    let(:runtime) do
      Samagotchi::Hooks::Runtime.new(
        notify: ->(**kw) { calls << [:notify, kw] },
        ask_user: ->(question) { calls << [:ask, question]; { selected: ["a"], freeform: nil } },
        stop_turn: ->(**kw) { calls << [:stop, kw]; true }
      )
    end

    before { subject.runtime = runtime }

    it "routes notify with the text, level, fallback_for and the calling hook's label" do
      subject.register_bundle("kn", :after_turn, hook_name: "k.rb") { |e| e[:notify].call("looks off", level: :warn) }
      subject.register(:after_turn) { |e| e[:notify].call("fine", fallback_for: :display) }
      subject.fire(:after_turn, { type: :after_turn })
      expect(calls).to eq([[:notify, { text: "looks off", level: :warn, hook: "k.rb (bundle kn)" }],
                           [:notify, { text: "fine", level: :info, hook: "turn hook", fallback_for: :display }]])
    end

    it "routes ask_user with defaults filled in and returns the runtime's answer" do
      answer = nil
      subject.register(:before_turn) { |e| answer = e[:ask_user].call(question: "which?", options: %w[a b]) }
      subject.fire(:before_turn, { type: :before_turn })
      expect(calls).to eq([[:ask, Samagotchi::HookQuestion.new(question: "which?", options: %w[a b], header: nil,
                                                               allow_freeform: false, hook: "turn hook")]])
      expect(answer).to eq(selected: ["a"], freeform: nil)
    end

    it "stop_turn cancels through the runtime and returns true" do
      stopped = nil
      subject.register(:before_generation) { |e| stopped = e[:stop_turn].call("enough") }
      subject.fire(:before_generation, { type: :before_generation, iteration: 1 })
      expect(calls).to eq([[:stop, { reason: "enough", hook: "turn hook" }]])
      expect(stopped).to be(true)
    end

    it "stop_turn from before_tool_call also denies the call" do
      verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute", content: "ls" })
      subject.register_bundle("kn", :before_tool_call, hook_name: "k.rb") { |e| e[:stop_turn].call("bad call") }
      subject.fire_each(:before_tool_call, { type: :before_tool_call, guardrail: verdict }) {}
      expect(verdict).to be_deny
      expect(verdict.reason).to eq("the turn was stopped by k.rb (bundle kn): bad call")
      expect(calls.map(&:first)).to eq([:stop])
    end

    it "stop_turn after the turn does nothing and returns false" do
      results = []
      subject.register(:after_turn) { |e| results << e[:stop_turn].call("late") }
      subject.register(:session_end) { |e| results << e[:stop_turn].call("late") }
      subject.fire(:after_turn, { type: :after_turn })
      subject.fire(:session_end, { type: :session_end })
      expect(results).to eq([false, false])
      expect(calls).to be_empty
    end
  end
end

RSpec.describe Samagotchi::Hooks::Registry, "the slow_step record" do
  subject(:registry) { described_class.new(clock: -> { now[0] }) }

  let(:now) { [100.0] }
  let(:dir) { Dir.mktmpdir("samagotchi-log") }
  let(:path) { File.join(dir, "chi.log") }

  before { Samagotchi::Log.configure(path: path) }
  after { FileUtils.remove_entry(dir) }

  # The hook's own work, on the injected clock.
  def work(seconds) = now[0] += seconds

  def slow_steps
    lines = File.exist?(path) ? File.readlines(path) : []
    lines.filter_map { |line| Samagotchi::LogLine.parse(line) }.select { |record| record.event == "slow_step" }
  end

  def slow_fields = slow_steps.map(&:fields)

  it "names a slow hook's bundle and event, from 1 s up, at info" do
    registry.register_bundle("kn", :after_turn, hook_name: "k.rb") { work(1.0) }
    registry.register_bundle("quick", :after_turn, hook_name: "q.rb") { work(0.99) }
    registry.fire(:after_turn, { type: :after_turn })

    expect(slow_steps).to match([have_attributes(level: "INFO", tag: "plugins")])
    # The keys and their order are github-pr's record's too (its spec), which adds result.
    expect(slow_fields.first.to_a).to eq([%w[bundle kn], %w[work hook], %w[step after_turn], %w[ms 1000]])
  end

  it "calls a config hook config and a turn's own hook turn, never by the label" do
    registry.register_persistent(:before_turn, label: "/Users/ann/secret/audit.rb (config)") { work(2) }
    registry.register(:before_turn) { work(3) }
    registry.fire(:before_turn, { type: :before_turn, prompt: "see https://example.com/x" })

    expect(slow_fields).to eq([{ "bundle" => "config", "work" => "hook", "step" => "before_turn", "ms" => "2000" },
                               { "bundle" => "turn", "work" => "hook", "step" => "before_turn", "ms" => "3000" }])
    expect(File.read(path)).not_to match(/secret|audit|example/)
  end

  it "records a slow hook that raises, without its error, beside hook_failed; the next hook still runs" do
    ran = []
    registry.register_bundle("kn", :before_turn, hook_name: "k.rb") do
      work(2)
      raise "no such file /etc/x"
    end
    registry.register(:before_turn) { ran << :next }
    registry.fire(:before_turn, { type: :before_turn })

    expect(ran).to eq([:next])
    expect(slow_fields).to eq([{ "bundle" => "kn", "work" => "hook", "step" => "before_turn", "ms" => "2000" }])
    expect(File.read(path).scan("hook_failed").size).to eq(1)
  end

  it "leaves out the time a hook waits for a person, and only that hook's own" do
    registry.runtime = Samagotchi::Hooks::Runtime.new(ask_user: ->(_question) { work(300) && nil })
    ask = ->(event) { event[:ask_user].call(question: "go on?", options: %w[yes no]) }
    registry.register_bundle("asks", :before_turn, hook_name: "a.rb", priority: 1, &ask)
    registry.register_bundle("both", :before_turn, hook_name: "b.rb", priority: 2) do |event|
      ask.call(event)
      work(1.5)
    end
    registry.register_bundle("works", :before_turn, hook_name: "c.rb", priority: 3) { work(2) }
    event = { type: :before_turn }
    registry.fire(:before_turn, event)

    expect(slow_fields.map { |fields| fields.values_at("bundle", "ms") }).to eq([%w[both 1500], %w[works 2000]])
    expect(event.keys).to contain_exactly(:type, :hook, :notify, :ask_user, :stop_turn, :steer, :stop_generation)
  end

  it "leaves out a wait that ends in an error" do
    registry.runtime = Samagotchi::Hooks::Runtime.new(ask_user: lambda { |_question|
      work(300)
      raise "gone"
    })
    registry.register(:before_turn) { |event| event[:ask_user].call(question: "go on?", options: %w[yes no]) }
    registry.fire(:before_turn, { type: :before_turn })

    expect(slow_steps).to eq([])
  end

  it "fire_each times the hooks, not its caller's block between them" do
    order = []
    registry.register_bundle("one", :before_tool_call, hook_name: "a.rb") { order << :one }
    registry.register_bundle("two", :before_tool_call, hook_name: "b.rb") do
      order << :two
      work(2)
    end
    registry.fire_each(:before_tool_call, { type: :before_tool_call }) do
      order << :yielded
      work(60)
    end

    expect(order).to eq(%i[one yielded two yielded])
    expect(slow_fields).to eq([{ "bundle" => "two", "work" => "hook", "step" => "before_tool_call", "ms" => "2000" }])
  end

  it "says nothing for a stream hook: stream_hook_slow does (StreamWatch)" do
    registry.register(:generation_progress) { work(5) }
    registry.fire_each(:generation_progress, { type: :generation_progress }) {}

    expect(slow_steps).to eq([])
  end
end

RSpec.describe Samagotchi::Hooks, "Hooks.wrap's failure notice" do
  # A hook's wrap whose label names the file, the bundle and the event.
  def wrapped(policy:, on_failure: nil, &block)
    Samagotchi::Hooks.wrap(label: "audit.rb (bundle b) after_tool_call hook", event: :after_tool_call,
                           policy: policy, echo: false, on_failure: on_failure, &block)
  end

  it "tells the notice for an on_error: skip hook, though nothing is logged" do
    told = []
    allow(Samagotchi::Log).to receive(:warn)
    hook = wrapped(policy: :skip, on_failure: ->(label, failed) { told << [label, failed] }) { |_event| raise "silent" }
    hook.call({ type: :after_tool_call })
    expect(told).to eq([["audit.rb (bundle b) after_tool_call hook", "RuntimeError: silent"]])
    expect(Samagotchi::Log).not_to have_received(:warn)
  end

  it "tells every firing of a :log hook, as the log has each of them" do
    told = []
    allow(Samagotchi::Log).to receive(:warn)
    hook = wrapped(policy: :log, on_failure: ->(_label, failed) { told << failed }) { |_event| raise "boom" }
    2.times { hook.call({ type: :after_tool_call }) }
    expect(told).to eq(["RuntimeError: boom", "RuntimeError: boom"])
    expect(Samagotchi::Log).to have_received(:warn).with(:hooks, "hook_failed", any_args).twice
  end

  it "tells a fail_closed hook and still denies the call" do
    told = []
    verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute" })
    hook = described_class.wrap(label: "guardrail g.rb (bundle b) before_tool_call hook", event: :before_tool_call,
                                policy: :deny, echo: false, on_failure: ->(_label, failed) { told << failed }) { |_event| raise "boom" }
    hook.call({ type: :before_tool_call, guardrail: verdict })
    expect(verdict).to be_deny
    expect(told).to eq(["RuntimeError: boom"])
  end

  it "tells nothing for a config hook, which is given no notice to make" do
    allow(Samagotchi::Log).to receive(:warn)
    hook = described_class.wrap(label: "audit.rb (config)", event: :before_turn, policy: :skip) { |_event| raise "silent" }
    expect { hook.call({ type: :before_turn }) }.not_to raise_error
    expect(Samagotchi::Log).not_to have_received(:warn)
  end

  it "swallows a notice that raises: the policy still holds" do
    allow(Samagotchi::Log).to receive(:debug)
    verdict = Samagotchi::Guardrails::Verdict.new(call: { name: "execute" })
    hook = described_class.wrap(label: "guardrail g.rb (bundle b) before_tool_call hook", event: :before_tool_call,
                                policy: :deny, echo: false,
                                on_failure: ->(_label, _failed) { raise "the notice itself is broken" }) { |_event| raise "boom" }
    expect { hook.call({ type: :before_tool_call, guardrail: verdict }) }.not_to raise_error
    expect(verdict).to be_deny
    expect(Samagotchi::Log).to have_received(:debug).with(:hooks, "hook_failure_not_told", any_args)
  end
end
