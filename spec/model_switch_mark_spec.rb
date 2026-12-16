# frozen_string_literal: true

require "samagotchi/model_switch_mark"
require "samagotchi/session_commands"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/turn_flow"
require "samagotchi/bridge/card_store"

# The line a /model switch leaves (ModelSwitchMark): its words, and when
# SessionCommands#switch_model leaves it. Its place in cards.json is
# card_store_spec's; the page's drawing is model_mark.test.js's.
RSpec.describe Samagotchi::ModelSwitchMark do
  let(:at) { Time.new(2026, 12, 3, 9, 31, 0) }

  it "reads from → to · the worker's short date and time" do
    expect(described_class.text(from: "gemma-4", to: "qwen-3.5", now: at)).to eq("gemma-4 → qwen-3.5 · Dec 3, 09:31")
  end

  it "is a hook notice of hook model outside any turn, in the store's or the saved file's shape" do
    expect(described_class.mark?(type: :hook_notice, hook: "model", text: "a → b · x", in_turn: false)).to be(true)
    expect(described_class.mark?("type" => "hook_notice", "hook" => "model", "in_turn" => false)).to be(true)
    # A served follow's row is the turn's own.
    expect(described_class.mark?(type: :hook_notice, hook: "model", in_turn: true)).to be(false)
    expect(described_class.mark?(type: :hook_notice, hook: "skills", in_turn: false)).to be(false)
    expect(described_class.mark?(type: :card, hook: "model", in_turn: false)).to be(false)
    expect(described_class.mark?(nil)).to be(false)
  end

  describe "SessionCommands#switch_model" do
    before do
      allow_any_instance_of(Samagotchi::Client).to receive(:server_props).and_return(nil)
      allow(Samagotchi::ConfigFile).to receive(:write_default_model!)
      allow(Samagotchi::ConfigFile).to receive(:write_model_alias!).and_return(nil)
      Samagotchi::MessageTime.source = -> { at }
      engine.session = session
      engine.subscribe(observer: ->(event) { seen << event })
    end

    after { Samagotchi::MessageTime.reset! }

    let(:registry) do
      Samagotchi::HostRegistry.new(hosts_config: {
        "alpha" => { host: "alpha.test", port: 1111 },
        "beta" => { host: "beta.test", port: 2222 }
      })
    end
    let(:engine) { Samagotchi::Engine.new(host_registry: registry, model_name: "beta:Qwen3-14B") }
    let(:seen) { [] }
    let(:commands) do
      described = Samagotchi::SessionCommands
      described.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine), default_model: "alpha:gemma-small",
                    save: ->(_session) {})
    end
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "beta:Qwen3-14B", working_directory: Dir.pwd).tap do |s|
        s.messages = [{ role: "user", content: "hi" }, { role: "model", content: "hello" }]
      end
    end

    def marks = seen.select { |event| event.is_a?(Hash) && event[:type] == :hook_notice && event[:hook] == "model" }

    # What a worker's command thread does (CommandQueuePart#run_command_line):
    # the command's notices are held, then announced after its command_ran.
    def run(line)
      result, held = engine.holding_announcements { commands.run(line) }
      held.each { |event| seen << event }
      result
    end

    it "leaves one between-turns notice, hook model, the bar's names before and after, for a switch that changed" do
      result = run("/model alpha:other --yes")

      expect(result.changed).to eq([:model])
      expect(marks).to eq([{ type: :hook_notice, hook: "model", text: "beta:Qwen3-14B → alpha:other · Dec 3, 09:31",
                             level: :info, between_turns: true }])
    end

    it "leaves none for the same model, for the question before --yes, or before the first model reply" do
      run("/model beta:Qwen3-14B --yes")
      asked = run("/model alpha:other")
      expect(asked.confirm).not_to be_nil
      expect(marks).to eq([])

      session.messages = [{ role: "user", content: "hi" }]
      expect(run("/model alpha:other").changed).to eq([:model])
      expect(marks).to eq([])
    end

    it "marks clear, --default and --alias when the model changed, and a clear onto the same model not" do
      run("/model alpha:other --default --yes")
      run("/model clear --yes")
      run("/model beta:Qwen3-14B --alias fast --yes")
      run("/model clear --yes")

      expect(marks.map { |event| event[:text] }).to eq(["beta:Qwen3-14B → alpha:other · Dec 3, 09:31",
                                                        "alpha:other → beta:Qwen3-14B · Dec 3, 09:31",
                                                        "beta:Qwen3-14B → alpha:other · Dec 3, 09:31"])
    end

    it "names an alias as typed, as the bar shows it, not its target" do
      allow(Samagotchi::ConfigFile).to receive(:model_aliases).and_return("fast" => "alpha:other")
      run("/model fast --yes")

      expect(engine.effective_model_ref).to eq("alpha:other")
      expect(marks.map { |event| event[:text] }).to eq(["beta:Qwen3-14B → fast · Dec 3, 09:31"])
    end

    describe "a /model that failed" do
      let(:text) { "still beta:Qwen3-14B; nosuchhost:x: unknown host 'nosuchhost' in model 'nosuchhost:x'; the configured hosts are alpha, beta" }

      before do
        allow(Samagotchi::ModelProfile).to receive(:check_host!).and_wrap_original do |original, name, **opts|
          raise Samagotchi::ModelProfile::UnknownHost, "unknown host 'nosuchhost' in model '#{name}'; the configured hosts are alpha, beta\nmore" if name.start_with?("nosuchhost")

          original.call(name, **opts)
        end
      end

      it "leaves a warn notice with the model it stays on and the error's first line, also for --yes and before a reply" do
        session.messages = []
        result = run("/model nosuchhost:x --yes")
        run("/model nosuchhost:x")

        expect(result.status).to eq(:error)
        expect(marks.size).to eq(2)
        expect(marks.first).to eq({ type: :hook_notice, hook: "model", text: text, level: :warn, between_turns: true })
        expect(engine.effective_model_ref).to eq("beta:Qwen3-14B")
      end

      it "is in the CardStore as a model mark, and not in the messages" do
        store = Samagotchi::Bridge::CardStore.new
        before = Marshal.load(Marshal.dump(session.messages))
        run("/model nosuchhost:x --yes")
        marks.each { |event| store.call(event) }

        expect(store.list.map { |entry| described_class.mark?(entry) }).to eq([true])
        expect(store.list.first).to include(level: :warn, in_turn: false)
        expect(session.messages).to eq(before)
      end

      it "leaves none for a /model that only asked, nor for a switch that worked" do
        run("/model alpha:other")
        run("/model alpha:other --yes")

        expect(marks.map { |event| event[:level] }).to eq([:info])
      end
    end

    it "adds no byte to the conversation: the messages are the same before and after a marked switch" do
      before = Marshal.load(Marshal.dump(session.messages))
      run("/model alpha:other --yes")

      expect(marks.size).to eq(1)
      expect(session.messages).to eq(before)
    end
  end
end
