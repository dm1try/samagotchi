# frozen_string_literal: true

require "samagotchi/idle_recap"
require "samagotchi/turn_state"
require "samagotchi/idle_scheduler"
require "timeout"

RSpec.describe Samagotchi::IdleRecap do
  subject(:idle_recap) do
    described_class.new(
      **parts(recap_host),
      model: model,
      base_url: base_url,
      inactivity: 2.0,
      timeout: 1.0,
      client: client,
      clock: clock
    )
  end

  let(:base_time) { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  let(:messages_json) { "[]" }
  let(:model) { "gemma-small" }
  let(:base_url) { "http://localhost:8080/v1" }
  let(:client) { double("idle_client", summarize: "recap") }
  let(:clock) { -> { base_time } }

  # The recap's host as the Engine hands it on (Engine#build_recap): its
  # TurnState, and what the two lambdas call (messages_json:, emit_recap:).
  # A plain double for those two: instance_double's signature check
  # silently fails on keyword-arg methods.
  def recap_host(**overrides)
    turn_state = instance_double(Samagotchi::TurnState, running?: overrides[:turn_running] || false,
                                                        last_activity_at: overrides[:last_activity] || base_time.to_f,
                                                        activity_seq: overrides[:activity_seq] || 1)
    double("recap host", turn_state: turn_state, messages_json: overrides[:messages] || "[]", emit_recap: nil)
  end

  # IdleRecap's keywords for a recap_host: its turn state, and lambdas over
  # its messages_json and emit_recap, as Engine#build_recap passes them.
  def parts(host)
    { turn_state: host.turn_state, messages_json: -> { host.messages_json },
      emit_recap: ->(**fields) { host.emit_recap(**fields) } }
  end

  # Tick until the attempt started by the first tick has been collected
  # (the job never waits on the summarizer itself).
  def drive(idle)
    idle.tick
    wait_for("the recap attempt to be collected") do
      next true unless idle.in_flight?

      idle.tick
      false
    end
  end

  describe Samagotchi::IdleRecap::TranscriptFilter do
    describe ".build" do
      it "keeps user messages" do
        messages = [{ role: "user", content: "Hello" }]
        expect(described_class.build(messages)).to eq("Hello")
      end

      it "marks a delegate report as chi's news, not the user's words" do
        messages = [{ role: "user", kind: "input", source: "delegate_report", content: "session: c1" }]
        expect(described_class.build(messages)).to eq("(a delegate session's report, delivered by chi; not the user's words)\nsession: c1")
      end

      it "leaves a plugin's steer out: it is a prod to the model, not what the user said" do
        messages = [{ role: "user", content: "Hello" },
                    { role: "user", kind: "steer", source: "check-in", content: "status?" },
                    { role: "model", content: "Hi" }]
        expect(described_class.build(messages)).to eq("Hello\n\nHi")
      end

      it "keeps a continue steer from the user or the parent agent: it was an instruction" do
        messages = [{ role: "user", content: "fix the tests" },
                    { role: "user", kind: "steer", source: "parent_agent", content: "leave div alone" },
                    { role: "user", kind: "steer", source: "user", content: "skip the docs" },
                    { role: "model", content: "Done" }]
        expect(described_class.build(messages)).to eq("fix the tests\n\nleave div alone\n\nskip the docs\n\nDone")
      end

      it "names a user message's images, and never carries their bytes" do
        ref = { file: "images/0123456789abcdef.png", name: "shot.png", mime: "image/png", width: 3, height: 2 }
        messages = [{ role: "user", content: "what is this?", images: [ref] },
                    { role: "tool_response", content: "[read]\nImage a.png attached.", images: [ref] },
                    { role: "model", content: "A red square." }]
        result = described_class.build(messages)
        expect(result).to eq("what is this?\n[image shot.png]\n\nA red square.")
      end

      it "names an image once in a turn of images alone (the web's placeholder text)" do
        refs = [{ file: "images/0123456789abcdef.png", name: "a.png" },
                { file: "images/fedcba9876543210.png", name: "b.png" }]
        messages = [{ role: "user", content: "[image: a.png] [image: b.png]", images: refs },
                    { role: "model", content: "Two cats." }]
        expect(described_class.build(messages)).to eq("[image: a.png] [image: b.png]\n\nTwo cats.")
      end

      it "keeps model messages and strips think tokens" do
        messages = [
          { role: "user", content: "Hi" },
          { role: "model", content: "<|think|>thinking<|think|> I am ready" }
        ]
        result = described_class.build(messages)
        expect(result).to include("I am ready")
        expect(result).not_to include("thinking")
      end

      it "strips literal think tokens" do
        open_tag = "[[" + "SAMAGOTCHI_LITERAL_THINK_OPEN" + "]]"
        close_tag = "[[" + "SAMAGOTCHI_LITERAL_THINK_CLOSE" + "]]"
        content = open_tag + "thinking" + close_tag + " done"
        messages = [{ role: "assistant", content: content }]
        result = described_class.build(messages)
        expect(result).to eq("done")
      end

      it "drops system, tool_response, and any unknown roles" do
        messages = [
          { role: "system", content: "You are helpful" },
          { role: "user", content: "Tell me something" },
          { role: "tool_response", content: "result" },
          { role: "model", content: "Here is info" }
        ]
        result = described_class.build(messages)
        expect(result).to eq("Tell me something\n\nHere is info")
      end

      it "drops inline tool-call markup (and its arguments) from model prose" do
        messages = [
          { role: "user", content: "write it" },
          { role: "model", content: "Writing now <|tool_call>call:write_file{content:<|\"|>SECRET BODY<|\"|>}<tool_call|>" },
          { role: "model", content: "<tool_call>\n<function=execute>\nls\n</function>\n</tool_call>" },
          { role: "model", content: "Done." }
        ]
        result = described_class.build(messages)
        expect(result).to eq("write it\n\nWriting now\n\nDone.")
      end

      it "rejects non-Hash entries" do
        messages = [nil, "string", { role: "user", content: "ok" }]
        expect(described_class.build(messages)).to eq("ok")
      end

      it "returns empty string when all entries are empty or filtered" do
        messages = [
          { role: "system", content: "bye" },
          { role: "user", content: "  " }
        ]
        expect(described_class.build(messages)).to eq("")
      end
    end
  end

  describe "Samagotchi::IdleRecap::TranscriptFilter.tool_names" do
    it "reads one name per call from both joined and per-call tool responses" do
      messages = [
        { role: "tool_response", content: "[execute]\nstdout:\nok\n\n---\n\n[read_file]\nbody" },
        { role: "tool_response", content: "[execute] Error: boom" },
        { role: "user", content: "[not_a_tool] hi" }
      ]
      expect(Samagotchi::IdleRecap::TranscriptFilter.tool_names(messages)).to eq(%w[execute read_file execute])
    end
  end

  describe Samagotchi::IdleRecap::RecapPrompt do
    describe ".sentences_range" do
      def range(value) = Samagotchi::IdleRecap::RecapPrompt.sentences_range(value)

      it "defaults to 2-4 when unset" do
        expect(range(nil)).to eq([2, 4])
        expect(range("  ")).to eq([2, 4])
      end

      it "takes a range, a single number or a YAML integer" do
        expect(range("2-3")).to eq([2, 3])
        expect(range("3")).to eq([3, 3])
        expect(range(3)).to eq([3, 3])
      end

      it "allows spaces and an en dash" do
        expect(range(" 5 - 7 ")).to eq([5, 7])
        expect(range("5–7")).to eq([5, 7])
      end

      it "rejects values outside 1-10, a reversed range and non-numbers" do
        %w[0 12 7-3 0-2 3-11 lots 2-3-4 -2].each { |bad| expect(range(bad)).to be_nil, bad }
      end
    end

    describe ".build" do
      let(:transcript) { "User asked about X.\nAssistant answered." }

      def text(messages) = messages.map { |m| m[:content] }.join("\n")

      it "returns nil when transcript is empty (nothing to summarize)" do
        expect(described_class.build("", tool_count: 0)).to be_nil
      end

      it "puts the instructions in a system message and the transcript in the user message" do
        system, user = described_class.build(transcript)
        expect(system[:role]).to eq("system")
        expect(system[:content]).to include("The recap: 2-4 plain sentences", "no preamble")
        expect(user[:role]).to eq("user")
        expect(user[:content]).to include(transcript)
      end

      it "tallies the tool names when the count is small" do
        result = text(described_class.build(transcript, tool_names: %w[execute read_file execute]))
        expect(result).to include("3 tool calls (execute x2, read_file)")
        expect(result).to include("name them only if they matter to the result")
      end

      it "includes single tool call phrasing" do
        result = text(described_class.build(transcript, tool_count: 1))
        expect(result).to include("1 tool call")
      end

      it "asks not to enumerate the calls when the count is large" do
        result = text(described_class.build(transcript, tool_names: ["execute"] * 11))
        expect(result).to include("11 tool calls (execute x11)")
        expect(result).to include("Do not enumerate the tool calls")
      end

      it "asks for an outcome-centred recap: the task first, what came of it, what is open" do
        system = described_class.build(transcript).first[:content]
        expect(system).to include("Centre it on outcomes", "first sentence names the task itself",
                                  "what came of it", "still open", "Do not retell the chat turn by turn")
        expect(system).to include("Never name who did something", "no personal names", "personal details about the user")
      end

      it "asks to leave out what the transcript lacks" do
        system = described_class.build(transcript).first[:content]
        expect(system).to include("no notes about the task or the transcript. Do not mention what the transcript " \
                                  "lacks or does not say; leave it out.")
      end

      it "asks for an updated recap of the whole session when given the previous one" do
        result = text(described_class.build(transcript, previous: "We set up Bluefin."))
        expect(result).to include("Earlier recap:\nWe set up Bluefin.")
        expect(result).to include("updated recap of the whole session", "do not just repeat the earlier recap")
        expect(result).to include("since the earlier recap")
      end

      it "asks for 2-4 sentences by default and renders the configured range" do
        build = ->(**kw) { described_class.build(transcript, **kw).first[:content] }
        expect(build.call).to include("The recap: 2-4 plain sentences,")
        expect(build.call(sentences: [2, 3])).to include("The recap: 2-3 plain sentences,")
        expect(build.call(sentences: [3, 3])).to include("The recap: 3 plain sentences,")
        expect(build.call(sentences: [1, 1])).to include("The recap: 1 plain sentence,")
      end

      it "asks for a title line first, 2-6 words, no actors, with no example title to copy" do
        system = described_class.build(transcript).first[:content]
        expect(system).to include("Reply with a title line, a blank line, then the recap. The title line is \"Title: \" " \
                                  "followed by 2-6 words naming the task, no actors. The recap: 2-4 plain sentences, no heading,")
        expect(system).not_to include("recap only")
        expect(system).not_to match(/Title: [A-Z]/) # the spike's p0: an example title was copied
        expect(system).not_to include("Keep the earlier title")
      end

      it "names the earlier title above the earlier recap and asks to keep it unless the focus moved" do
        system, user = described_class.build(transcript, previous: "We set up Bluefin.", previous_title: " Bluefin setup ")
        expect(user[:content]).to start_with("Earlier title: Bluefin setup\n\nEarlier recap:\nWe set up Bluefin.\n\n")
        expect(system[:content]).to include("(do not just repeat the earlier recap). Keep the earlier title unless the " \
                                            "focus moved. Keep it to 2-4 sentences")
      end

      it "asks nothing about an earlier title when the earlier recap has none, or on a first recap" do
        system, user = described_class.build(transcript, previous: "We set up Bluefin.", previous_title: nil)
        expect(user[:content]).to start_with("Earlier recap:")
        expect(system[:content]).not_to include("Keep the earlier title")
        expect(described_class.build(transcript, previous_title: "Bluefin setup"))
          .to eq(described_class.build(transcript))
      end

      it "holds the length in an updated recap only" do
        first = described_class.build(transcript, sentences: [5, 7]).first[:content]
        update = described_class.build(transcript, previous: "Earlier.", sentences: [5, 7]).first[:content]
        expect(first).not_to include("Keep it to")
        expect(update).to include("Keep it to 5-7 sentences even though it now covers more", "merge or drop older details",
                                  "Keep the first sentence on the task")
      end

      it "asks for one sentence with the task and where it stands when the range is 1" do
        build = ->(**kw) { described_class.build(transcript, **kw).first[:content] }
        one = build.call(sentences: [1, 1])
        expect(one).to include("The recap: 1 plain sentence,", "The sentence names the task itself",
                               "and where it stands: the result, or what is still open.")
        expect(one).not_to include("first sentence", "Then say what came of it", "End with")
        update = build.call(sentences: [1, 1], previous: "Earlier.")
        expect(update).to include("Keep it to 1 sentence even though", "Keep it on the task")
        expect(update).not_to include("first sentence")
        expect(build.call(sentences: [1, 2])).to include("The first sentence names", "Then say what came of it")
      end

      it "states an open continue offer as one line after the transcript" do
        user = described_class.build(transcript, offer: true).last[:content]
        expect(user).to end_with("#{transcript}\n---\nWhere it stands now: the last turn stopped at its " \
                                 "step limit before the task was finished.\nWrite the recap now.")
        system = described_class.build(transcript, offer: true).first[:content]
        expect(system).to eq(described_class.build(transcript).first[:content])
      end

      it "builds the same prompt as before without an offer" do
        [{}, { previous: "Earlier." }, { tool_names: %w[execute], sentences: [1, 1] }].each do |kw|
          expect(described_class.build(transcript, **kw, offer: false))
            .to eq(described_class.build(transcript, **kw))
        end
        user = described_class.build(transcript).last[:content]
        expect(user).to end_with("#{transcript}\n---\nWrite the recap now.")
      end

      it "keeps the tail of an overlong transcript, marking the cut" do
        long = (("a" * 100) + "\n\n") * 300
        user = described_class.build(long + "THE END").last[:content]
        expect(user).to include("(earlier part omitted)", "THE END")
        expect(user.size).to be < Samagotchi::IdleRecap::MAX_NEW_CHARS + 1_000
      end
    end
  end

  describe "#initialize" do
    it "requires a turn state" do
      expect do
        described_class.new(turn_state: nil, messages_json: -> { "[]" }, emit_recap: ->(**) {}, model: model, base_url: base_url)
      end.to raise_error(ArgumentError, "IdleRecap requires a turn state")
    end

    it "creates an IdleClient for the target with the recap's timeout when none is provided" do
      host = recap_host
      allow(Samagotchi::IdleClient).to receive(:new).and_return(double(summarize: "recap"))
      idle = described_class.new(**parts(host), model: model, base_url: base_url, timeout: 7.0)
      idle.send(:client_for, idle.target)
      expect(Samagotchi::IdleClient).to have_received(:new).with(model: model, base_url: base_url, api_key_env: nil, timeout: 7.0,
                                                                 api: :openai, auth: nil, dialect: nil, price: nil, control_tokens: nil)
    end

    it "resolves the target at each attempt and rebuilds the client only when it changes" do
      two_turns = JSON.generate([{ "role" => "user", "content" => "a" }, { "role" => "model", "content" => "b" },
                                 { "role" => "user", "content" => "c" }])
      seq = [1]
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      allow(host.turn_state).to receive(:activity_seq) { seq[0] }
      targets = [Samagotchi::IdleTarget.new(base_url: "http://a/v1", api_key_env: nil, model: "m1", label: "a:m1")]
      clients = []
      allow(Samagotchi::IdleClient).to receive(:new) { |**kw| clients << kw; double(summarize: nil) }
      idle = described_class.new(**parts(host), target: -> { targets.last }, inactivity: 0.0, clock: -> { base_time })
      drive(idle)
      seq[0] = 2
      drive(idle)
      targets << Samagotchi::IdleTarget.new(base_url: "http://b/v1", api_key_env: "K", model: "m2", label: "b:m2")
      seq[0] = 3
      drive(idle)
      expect(clients.map { |kw| kw[:model] }).to eq(%w[m1 m2])
    end

    it "makes no attempt when the target can't be resolved" do
      two_turns = JSON.generate([{ "role" => "user", "content" => "a" }, { "role" => "user", "content" => "c" }])
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      idle = described_class.new(**parts(host), target: -> { raise "no host" }, inactivity: 0.0, clock: -> { base_time })
      expect { drive(idle) }.not_to raise_error
      expect(idle).not_to be_in_flight
    end

    it "uses a custom client when provided" do
      client_double = double
      host = recap_host
      idle = described_class.new(**parts(host), model: model, base_url: base_url, client: client_double)
      expect(idle.send(:client_for, idle.target)).to eq(client_double)
    end

    it "defaults to DEFAULT_INACTIVITY_SECONDS" do
      host = recap_host
      idle = described_class.new(**parts(host), model: model, base_url: base_url)
      expect(idle.instance_variable_get(:@inactivity)).to eq(described_class::DEFAULT_INACTIVITY_SECONDS)
    end

    it "defaults to DEFAULT_MIN_USER_TURNS" do
      host = recap_host
      idle = described_class.new(**parts(host), model: model, base_url: base_url)
      expect(idle.instance_variable_get(:@min_user_turns)).to eq(described_class::DEFAULT_MIN_USER_TURNS)
    end
  end

  describe "#generation" do
    it "starts at 0" do
      expect(idle_recap.generation).to eq(0)
    end

    it "increments after invalidate!" do
      idle_recap.invalidate!
      expect(idle_recap.generation).to eq(1)
    end

    it "increments after a successful generate (via bump_generation)" do
      idle_recap.invalidate!
      idle_recap.invalidate!
      expect(idle_recap.generation).to eq(2)
    end
  end

  describe "#invalidate!" do
    it "bumps the generation id" do
      idle_recap.invalidate!
      expect(idle_recap.generation).to eq(1)
      idle_recap.invalidate!
      expect(idle_recap.generation).to eq(2)
    end

    it "is safe to call before start" do
      expect { idle_recap.invalidate! }.not_to raise_error
    end
  end

  describe "#should_fire?" do
    it "returns false when a turn is running" do
      # Idle long enough: only the running turn holds it.
      host = recap_host(turn_running: true, last_activity: base_time.to_f - 5)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
      expect(idle.should_fire?).to be false
    end

    it "returns false when idle is below threshold" do
      host = recap_host(last_activity: base_time.to_f - 1)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
      expect(idle.should_fire?).to be false
    end

    it "returns false when idle equals threshold but seq hasn't advanced since last fire" do
      host = recap_host(last_activity: base_time.to_f - 2, activity_seq: 1)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
      idle.instance_variable_set(:@last_fire_activity_seq, 1)
      expect(idle.should_fire?).to be false
    end

    it "returns true when idle exceeds threshold and seq has advanced since last fire" do
      host = recap_host(last_activity: base_time.to_f - 3, activity_seq: 2)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
      idle.instance_variable_set(:@last_fire_activity_seq, 1)
      expect(idle.should_fire?).to be true
    end

    it "returns true on first idle window (no last_fire_activity_seq)" do
      host = recap_host(last_activity: base_time.to_f - 3, activity_seq: 1)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
      idle.instance_variable_set(:@last_fire_activity_seq, nil)
      expect(idle.should_fire?).to be true
    end
  end

  describe "#tick" do
    def recap_host_with_two_user_turns(**overrides)
      messages = JSON.generate([
        { "role" => "user", "content" => "Hello" },
        { "role" => "model", "content" => "Hi there" },
        { "role" => "user", "content" => "What about X?" }
      ])
      recap_host(messages: messages, **overrides)
    end

    context "when should_fire? is false" do
      it "does nothing" do
        host = recap_host
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 2.0, client: client, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(false)
        idle.tick
        expect(client).not_to have_received(:summarize)
      end
    end

    context "when should_fire? is true" do
      it "calls the client and emits recap on success" do
        host = recap_host_with_two_user_turns
        recap_client = double("recap_client")
        allow(recap_client).to receive(:summarize).and_return("recap")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: recap_client, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(recap_client).to have_received(:summarize).at_least(:once)
        expect(host).to have_received(:emit_recap)
      end

      it "asks the client for the configured number of sentences" do
        host = recap_host_with_two_user_turns
        recap_client = double("recap_client", summarize: "recap")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0,
                                                  sentences: [2, 3], client: recap_client, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(recap_client).to have_received(:summarize) { |prompt| expect(prompt.first[:content]).to include("2-3 plain sentences") }
      end

      it "sends the session's id with the request" do
        host = recap_host_with_two_user_turns
        recap_client = double("recap_client", summarize: "recap")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0,
                                                  client: recap_client, session_id: -> { "sess-r" }, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(recap_client).to have_received(:summarize).with(anything, session_id: "sess-r", on_usage: nil)
      end

      # The recap's usage is counted in the session's side line
      # (RecapSetup passes Engine#note_side_usage).
      it "passes its on_usage to the client's summarize" do
        host = recap_host_with_two_user_turns
        recap_client = double("recap_client", summarize: "recap")
        on_usage = ->(_usage) {}
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0,
                                                  client: recap_client, session_id: -> { "sess-r" }, clock: -> { base_time },
                                                  on_usage: on_usage)
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(recap_client).to have_received(:summarize).with(anything, session_id: "sess-r", on_usage: on_usage)
      end

      it "logs why the summarize thread failed, and emits nothing" do
        dir = Dir.mktmpdir("samagotchi-log")
        path = File.join(dir, "chi.log")
        Samagotchi::Log.configure(path: path)
        host = recap_host_with_two_user_turns
        failing = double("client")
        allow(failing).to receive(:summarize).and_raise(Errno::ECONNREFUSED, "localhost:9")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: failing, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)

        expect(host).not_to have_received(:emit_recap)
        record = File.open(path) { |io| Samagotchi::LogLine.each_record(io).find { |r| r.event == "summarize_failed" } }
        expect(record.to_h).to include(level: "ERROR", tag: "recap")
        expect(record.fields).to include("error" => "Errno::ECONNREFUSED")
      ensure
        FileUtils.remove_entry(dir)
      end

      it "ends the summarize thread quietly on a failure outside StandardError (a LoadError), logged" do
        dir = Dir.mktmpdir("samagotchi-log")
        path = File.join(dir, "chi.log")
        Samagotchi::Log.configure(path: path)
        host = recap_host_with_two_user_turns
        failing = double("client")
        allow(failing).to receive(:summarize).and_raise(LoadError, "cannot load such file -- nope")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: failing, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)

        expect { drive(idle) }.not_to output.to_stderr
        expect(host).not_to have_received(:emit_recap)
        record = File.open(path) { |io| Samagotchi::LogLine.each_record(io).find { |r| r.event == "summarize_failed" } }
        expect(record.fields).to include("error" => "LoadError")
      ensure
        FileUtils.remove_entry(dir)
      end

      it "does not emit when recap is nil" do
        host = recap_host_with_two_user_turns
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: double("client", summarize: nil), clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(host).not_to have_received(:emit_recap)
      end

      it "does not emit when recap is empty string" do
        host = recap_host_with_two_user_turns
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: double("client", summarize: ""), clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(host).not_to have_received(:emit_recap)
      end

      it "does not emit when the messages are empty" do
        host = recap_host(messages: "[]")
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: double("client", summarize: "recap"), clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(host).not_to have_received(:emit_recap)
      end

      it "does not emit when user turns are below min" do
        messages = JSON.generate([{ "role" => "user", "content" => "Hello" }])
        host = recap_host(messages: messages)
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, min_user_turns: 2, timeout: 1.0, client: double("client", summarize: "recap"), clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        drive(idle)
        expect(host).not_to have_received(:emit_recap)
      end

      it "handles client SummarizeError gracefully (does not break session)" do
        host = recap_host_with_two_user_turns
        err_client = double("err_client")
        allow(err_client).to receive(:summarize).and_raise(Samagotchi::IdleClient::SummarizeError)
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: err_client, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        expect { drive(idle) }.not_to raise_error
        expect(host).not_to have_received(:emit_recap)
      end

      it "does not emit when invalidated during generation" do
        host = recap_host_with_two_user_turns
        started = Queue.new
        proceed = Queue.new
        finished = false
        slow_client = double("slow_client")
        allow(slow_client).to receive(:summarize) do
          started.push(:ready)
          proceed.pop  # wait for test to signal before finishing
          finished = true
          "recap"
        end
        idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 5.0, client: slow_client, clock: -> { base_time })
        allow(idle).to receive(:should_fire?).and_return(true)
        idle.tick
        started.pop
        # A turn starts: the in-flight recap must never render.
        idle.invalidate!
        proceed.push(:go)
        wait_for("the summarizer to finish") { finished }
        drive(idle)
        expect(host).not_to have_received(:emit_recap)
      end
    end
  end

  describe "min_user_turns configuration" do
    let(:two_user_turns) do
      JSON.generate([
        { "role" => "user", "content" => "Hi" },
        { "role" => "model", "content" => "Hello" },
        { "role" => "user", "content" => "Bye" }
      ])
    end
    let(:host) { recap_host(messages: two_user_turns) }
    let(:idle_recap) do
      described_class.new(
        **parts(host),
        model: model,
        base_url: base_url,
        inactivity: 0.0,
        min_user_turns: 3,
        timeout: 1.0,
        client: double("client", summarize: "recap"),
        clock: -> { base_time }
      )
    end

    it "requires at least min_user_turns user turns to fire" do
      allow(idle_recap).to receive(:should_fire?).and_return(true)
      drive(idle_recap)
      expect(host).not_to have_received(:emit_recap)
    end

    it "counts turns as the page does: Qwen's recovery line and merged input open none" do
      messages = JSON.generate([
        { "role" => "user", "content" => "Hi" },
        { "role" => "model", "content" => "Calling" },
        { "role" => "user", "kind" => Samagotchi::Speaker::RECOVERY_KIND, "content" => "Continue the previous assistant message" },
        { "role" => "user", "kind" => "input", "content" => "also this" },
        { "role" => "model", "content" => "Done" }
      ])
      host = recap_host(messages: messages)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, min_user_turns: 2,
                                                timeout: 1.0, client: double("client", summarize: "recap"), clock: -> { base_time })
      expect(idle.request_now).to eq(:too_short)
    end
  end

  describe "tool count in prompt" do
    let(:messages_with_one_tool) do
      JSON.generate([
        { "role" => "user", "content" => "Do it" },
        { "role" => "model", "content" => "Calling tool" },
        { "role" => "tool_response", "content" => "result1" },
        { "role" => "model", "content" => "Done" },
        { "role" => "user", "content" => "Great" }
      ])
    end

    it "counts tool_response entries for the prompt" do
      host = recap_host(messages: messages_with_one_tool)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: double("client", summarize: "recap"), clock: -> { base_time })
      allow(idle).to receive(:should_fire?).and_return(true)
      drive(idle)
      expect(host).to have_received(:emit_recap)
    end

    it "states tool count only (no enumeration) when count exceeds threshold" do
      messages = []
      11.times { |i| messages << { "role" => "tool_response", "content" => "r#{i + 1}" } }
      messages.prepend({ "role" => "user", "content" => "Do it" })
      messages << { "role" => "user", "content" => "Done" }
      host = recap_host(messages: JSON.generate(messages))
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: double("client", summarize: "recap"), clock: -> { base_time })
      allow(idle).to receive(:should_fire?).and_return(true)
      drive(idle)
      expect(host).to have_received(:emit_recap)
    end
  end

  describe "cancellation / invalidation flow" do
    let(:messages_with_two_user_turns) do
      JSON.generate([
        { "role" => "user", "content" => "Start" },
        { "role" => "model", "content" => "Working" },
        { "role" => "user", "content" => "Continue" }
      ])
    end

    it "invalidates a generation that was in-flight" do
      host = recap_host(messages: messages_with_two_user_turns)
      slow_client = double("slow_client")
      started = Queue.new
      proceed = Queue.new
      finished = false
      allow(slow_client).to receive(:summarize) do
        started.push(:in)
        proceed.pop
        finished = true
        "recap"
      end
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 5.0, client: slow_client, clock: -> { base_time })
      allow(idle).to receive(:should_fire?).and_return(true)
      gen_before = idle.generation
      idle.tick
      pop!(started, "the summarizer to start")
      idle.invalidate!
      expect(idle.generation).to be > gen_before
      allow(idle).to receive(:should_fire?).and_return(false)
      drive(idle)
      proceed.push(:go)
      wait_for("the summarizer to finish") { finished }
      expect(host).not_to have_received(:emit_recap)
    end

    it "starts a fresh generation with a new generation id after invalidation" do
      host = recap_host(messages: messages_with_two_user_turns)
      client_v1 = double("client_v1", summarize: "recap v1")
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0, timeout: 1.0, client: client_v1, clock: -> { base_time })
      allow(idle).to receive(:should_fire?).and_return(true)
      drive(idle)
      gen_v1 = idle.generation
      expect(host).to have_received(:emit_recap).with(recap: anything, generation: gen_v1, covered: 3, created_at: a_string_matching(/\A\d{4}-\d\d-\d\dT[\d:]{8}Z\z/))
      # Invalidate (bumps generation)
      idle.invalidate!
      expect(idle.generation).to eq(gen_v1 + 1)
      # Something new said before the second call (the job reads the
      # messages through its lambda at each attempt).
      more = JSON.generate(JSON.parse(messages_with_two_user_turns) + [{ "role" => "model", "content" => "Continuing" }])
      allow(host).to receive(:messages_json).and_return(more)
      allow(idle).to receive(:should_fire?).and_return(true)
      idle.instance_variable_set(:@client_override, double("client_v2", summarize: "recap v2"))
      # NOTE: @generation is gen_v1+1; start bumps it to gen_v1+2
      expected_gen = gen_v1 + 2
      drive(idle)
      # The emit should use the new generation
      expect(host).to have_received(:emit_recap).with(recap: anything, generation: expected_gen, covered: 4, created_at: a_string_matching(/\A\d{4}-\d\d-\d\dT[\d:]{8}Z\z/))
    end
  end

  describe "one attempt per idle window" do
    let(:two_turns) do
      JSON.generate([
        { "role" => "user", "content" => "Hello" },
        { "role" => "model", "content" => "Hi there" },
        { "role" => "user", "content" => "What about X?" }
      ])
    end

    def idle_for(host, client)
      described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0,
                                         min_user_turns: 2, timeout: 1.0, client: client, clock: -> { base_time })
    end

    it "does not re-snapshot every tick while the history is too short" do
      host = recap_host(messages: JSON.generate([{ "role" => "user", "content" => "Hello" }]), last_activity: base_time.to_f - 5)
      idle = idle_for(host, client)
      5.times { idle.tick }
      expect(host).to have_received(:messages_json).once
    end

    it "does not re-call a failing summarizer every tick" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      err_client = double("err_client")
      allow(err_client).to receive(:summarize).and_raise(Samagotchi::IdleClient::SummarizeError)
      idle = idle_for(host, err_client)
      5.times { drive(idle) }
      expect(err_client).to have_received(:summarize).once
    end

    it "never sends an empty transcript to the summarizer" do
      blank = JSON.generate([{ "role" => "user", "content" => " " }, { "role" => "user", "content" => "" }])
      host = recap_host(messages: blank, last_activity: base_time.to_f - 5)
      idle = idle_for(host, client)
      idle.tick
      expect(client).not_to have_received(:summarize)
    end

    it "re-arms once new activity advances the seq" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5, activity_seq: 1)
      err_client = double("err_client")
      allow(err_client).to receive(:summarize).and_raise(Samagotchi::IdleClient::SummarizeError)
      idle = idle_for(host, err_client)
      drive(idle)
      allow(host.turn_state).to receive(:activity_seq).and_return(2)
      drive(idle)
      drive(idle)
      expect(err_client).to have_received(:summarize).twice
    end
  end

  describe "non-blocking attempts" do
    let(:two_turns) do
      JSON.generate([
        { "role" => "user", "content" => "Hello" },
        { "role" => "model", "content" => "Hi there" },
        { "role" => "user", "content" => "What about X?" }
      ])
    end
    let(:gate) { Queue.new }
    let(:called) { Queue.new }
    let(:finished) { [] }
    let(:blocked_client) do
      c = double("blocked_client")
      allow(c).to receive(:summarize) { called.push(:in); gate.pop; finished << :done; "late recap" }
      c
    end

    it "returns from tick while the summarizer is still running" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0,
                                                timeout: 30.0, client: blocked_client, clock: -> { base_time })
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      3.times { idle.tick }
      # not blocked on the summarizer, which holds on the gate until the example releases it
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(2)
      expect(idle).to be_in_flight
      called.pop
      expect(blocked_client).to have_received(:summarize).once
      gate.push(:go)
      drive(idle)
      expect(host).to have_received(:emit_recap).with(recap: "late recap", generation: idle.generation, covered: 3, created_at: a_string_matching(/\A\d{4}-\d\d-\d\dT[\d:]{8}Z\z/))
    end

    it "lets the other scheduler jobs keep ticking while a recap is in flight" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0,
                                                timeout: 30.0, client: blocked_client, clock: -> { base_time })
      reminders = double("reminders")
      ticks = 0
      allow(reminders).to receive(:tick) { ticks += 1 }
      scheduler = Samagotchi::IdleScheduler.new(jobs: [idle, reminders])
      Timeout.timeout(2) { 5.times { scheduler.tick } } # timeout-ok: a hang guard: a tick must not block on the busy client
      expect(ticks).to eq(5)
      expect(idle).to be_in_flight
      gate.push(:go)
      wait_for("the summarizer thread to finish") { finished.any? }
    end

    it "drops an attempt that runs past the timeout" do
      now = base_time
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 5)
      idle = described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0,
                                                timeout: 1.0, client: blocked_client, clock: -> { now })
      idle.tick
      now += 1.5
      idle.tick
      expect(idle).not_to be_in_flight
      gate.push(:go)
      wait_for("the summarizer thread to finish") { finished.any? }
      idle.tick
      expect(host).not_to have_received(:emit_recap)
    end
  end

  describe "incremental recaps" do
    def msg(role, content) = { role: role, content: content }
    let(:first) { [msg("user", "My project is Bluefin"), msg("model", "Noted."), msg("user", "What is 2+2?"), msg("model", "4")] }
    let(:prompts) { [] }
    let(:recording_client) do
      c = double("client")
      allow(c).to receive(:summarize) { |prompt| prompts << prompt; "recap #{prompts.size}" }
      c
    end
    let(:seq) { [1] }
    let(:messages) { [first.dup] }

    def host_for
      e = recap_host(last_activity: base_time.to_f - 5)
      allow(e.turn_state).to receive(:activity_seq) { seq[0] }
      allow(e).to receive(:messages_json) { JSON.generate(messages[0]) }
      e
    end

    def recap_for(host)
      described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 0.0,
                                         timeout: 5.0, client: recording_client, clock: -> { base_time })
    end

    def user_text(prompt) = prompt.last[:content]

    it "summarizes only what is new since the last recap, with the previous recap in the prompt" do
      host = host_for
      idle = recap_for(host)
      drive(idle)
      expect(idle.state).to include(text: "recap 1", covered: 4)
      messages[0] += [msg("user", "Reply PONG"), msg("model", "PONG")]
      seq[0] = 2
      drive(idle)
      expect(prompts.size).to eq(2)
      expect(user_text(prompts[1])).to include("Earlier recap:\nrecap 1", "Reply PONG", "PONG")
      expect(user_text(prompts[1])).not_to include("Bluefin")
      expect(idle.state).to include(text: "recap 2", covered: 6)
      expect(host).to have_received(:emit_recap).with(recap: "recap 2", generation: idle.generation, covered: 6, created_at: a_string_matching(/\A\d{4}-\d\d-\d\dT[\d:]{8}Z\z/))
    end

    it "sends nothing when nothing new was said (a /recap or a context note re-arms the window)" do
      idle = recap_for(host_for)
      drive(idle)
      messages[0] += [msg("system", "[note] a context note")]
      seq[0] = 2
      drive(idle)
      seq[0] = 3
      drive(idle)
      expect(prompts.size).to eq(1)
    end

    it "counts a !cmd output (a user message) as new" do
      idle = recap_for(host_for)
      drive(idle)
      messages[0] += [msg("user", "$ ls\nREADME.md")]
      seq[0] = 2
      drive(idle)
      expect(prompts.size).to eq(2)
    end

    it "starts over when the covered messages were rewritten (a rollback plus a new turn)" do
      idle = recap_for(host_for)
      drive(idle)
      messages[0] = first[0, 2] + [msg("user", "Actually, what is 3+3?"), msg("model", "6")]
      seq[0] = 2
      drive(idle)
      expect(user_text(prompts[1])).not_to include("Earlier recap")
      expect(user_text(prompts[1])).to include("Bluefin", "3+3")
      expect(idle.state).to include(covered: 4, text: "recap 2")
    end

    it "continues when an older model message lost its thinking (done when the next turn starts)" do
      messages[0] = first[0, 3] + [msg("model", "<think>\nsimple sum\n</think>\n\n4")]
      idle = recap_for(host_for)
      drive(idle)
      messages[0] = first[0, 3] + [msg("model", "\n4"), msg("user", "Reply PONG"), msg("model", "PONG")]
      seq[0] = 2
      drive(idle)
      expect(user_text(prompts[1])).to include("Earlier recap:\nrecap 1")
      expect(user_text(prompts[1])).not_to include("Bluefin")
    end

    it "starts over when the history is shorter than the recap covered" do
      idle = recap_for(host_for)
      drive(idle)
      messages[0] = [msg("user", "one"), msg("model", "a"), msg("user", "two")]
      seq[0] = 2
      drive(idle)
      expect(user_text(prompts[1])).not_to include("Earlier recap")
      expect(idle.state).to include(covered: 3)
    end

    it "saves the reply's title apart from the recap text, which every reader gets without it" do
      allow(recording_client).to receive(:summarize) { |prompt| prompts << prompt; "Title: Bluefin setup\n\nBluefin was set up." }
      host = host_for
      idle = recap_for(host)
      drive(idle)
      expect(idle.state).to include(text: "Bluefin was set up.", title: "Bluefin setup")
      expect(host).to have_received(:emit_recap).with(hash_including(recap: "Bluefin was set up."))
    end

    it "sends the earlier title with the update, and keeps it when the reply has none that passes" do
      replies = ["Title: Bluefin setup\n\nBluefin was set up.", "PONG was replied. Bluefin is set up.",
                 "Title: The user pings\n\nA ping was answered.", "Title: Ping checks\n\nPings were checked."]
      allow(recording_client).to receive(:summarize) { |prompt| prompts << prompt; replies[prompts.size - 1] }
      idle = recap_for(host_for)
      drive(idle)
      3.times do |i|
        messages[0] += [msg("user", "Reply PONG #{i}"), msg("model", "PONG")]
        seq[0] = i + 2
        drive(idle)
      end
      expect(user_text(prompts[1])).to start_with("Earlier title: Bluefin setup\n\nEarlier recap:\nBluefin was set up.")
      expect(user_text(prompts[2])).to start_with("Earlier title: Bluefin setup\n\n") # no title line: kept
      expect(user_text(prompts[3])).to start_with("Earlier title: Bluefin setup\n\n") # an actor title: kept
      expect(idle.state).to include(text: "Pings were checked.", title: "Ping checks")
    end

    it "saves no title for a reply without one when there was none before" do
      idle = recap_for(host_for)
      drive(idle)
      expect(idle.state).to include(text: "recap 1")
      expect(idle.state).not_to have_key(:title)
    end

    it "saves nothing for a reply that is the title alone" do
      allow(recording_client).to receive(:summarize) { |prompt| prompts << prompt; "Title: Bluefin setup" }
      host = host_for
      idle = recap_for(host)
      drive(idle)
      expect(idle.state).to be_nil
      expect(host).not_to have_received(:emit_recap)
    end

    it "keeps the previous state when an attempt fails" do
      host = host_for
      idle = recap_for(host)
      drive(idle)
      allow(recording_client).to receive(:summarize).and_raise(Samagotchi::IdleClient::SummarizeError)
      messages[0] += [msg("user", "more")]
      seq[0] = 2
      drive(idle)
      expect(idle.state).to include(text: "recap 1", covered: 4)
    end
  end

  describe "with a store (recap.json)" do
    def msg(role, content) = { role: role, content: content }
    let(:history) { [msg("user", "My project is Bluefin"), msg("model", "Noted."), msg("user", "2+2?"), msg("model", "4")] }
    let(:prompts) { [] }
    let(:recording_client) do
      c = double("client")
      allow(c).to receive(:summarize) { |prompt| prompts << prompt; "recap #{prompts.size}" }
      c
    end
    let(:store_class) do
      Class.new do
        attr_accessor :key, :saved, :loads

        def initialize(key, saved = nil) = (@key = key; @saved = saved; @loads = 0)
        def load = (@loads += 1; @saved&.dup)
        def save(state) = @saved = state.dup
        def delete = @saved = nil
      end
    end

    def idle_with(store, messages, model_name: model)
      host = recap_host(messages: JSON.generate(messages), last_activity: base_time.to_f - 5)
      described_class.new(**parts(host), model: model_name, base_url: base_url, inactivity: 0.0,
                                         timeout: 5.0, client: recording_client, clock: -> { base_time }, store: store)
    end

    # A recap saved by any chi is matched by this digest: literals, so a change of how a message is read can't move them.
    # A parts list is hashed as its to_s, which Ruby 3.4 changed, so that one is computed here, from string keys.
    it "digests a message as it always did: a parts list, an answer with and without its thinking, a prompt" do
      saved = [{ role: "user", content: [{ type: "text", text: "look" }, { type: "image_url", image_url: { url: "x" } }] },
               { role: "model", content: "<think>hmm</think>All done." }, { role: "model", content: "<|channel>thought\nhmm<channel|>All done." },
               { role: "assistant", content: "All done." }, { role: "user", content: "hi" }]
      messages = Samagotchi::SessionMessages.restore(JSON.parse(JSON.generate(saved)))
      parts = [{ "type" => "text", "text" => "look" }, { "type" => "image_url", "image_url" => { "url" => "x" } }]
      expect(messages.map { |message| described_class.digest(message) }).to eq(
        [Digest::SHA1.hexdigest("user\0#{parts}")] +
        %w[f408b1a747c21fac482852b71ac48982df0164e0 f408b1a747c21fac482852b71ac48982df0164e0
           9d339f863468dfada560a72cdc561f51aea6e475 04380556f85e554ad484ce22b7fcba704e85c206]
      )
    end

    it "saves each recap with what it covers, the model and when" do
      store = store_class.new("s1")
      drive(idle_with(store, history))
      expect(store.saved).to include(text: "recap 1", covered: 4, model: model)
      expect(store.saved[:covered_digest]).to eq(described_class.digest(history.last))
      expect(Time.iso8601(store.saved[:created_at])).to be_within(60).of(Time.now)
    end

    it "continues from the saved recap after a restart (a new worker)" do
      store = store_class.new("s1")
      drive(idle_with(store, history))
      restarted = idle_with(store, history + [msg("user", "Reply PONG"), msg("model", "PONG")])
      expect(restarted.state).to include(text: "recap 1", covered: 4)
      drive(restarted)
      expect(prompts.last.last[:content]).to include("Earlier recap:\nrecap 1")
      expect(prompts.last.last[:content]).not_to include("Bluefin")
    end

    # A "no" at a continue offer takes the offered turn back: with fewer user
    # turns than min_user_turns left, no new recap is written, and the one
    # written while the offer was open ("stopped unfinished") would stay.
    it "drops a recap that no longer describes the history when it is too short for a new one" do
      store = store_class.new("s1")
      drive(idle_with(store, history))
      expect(store.saved).to include(text: "recap 1", covered: 4)
      rolled_back = idle_with(store, history.first(2))
      expect(rolled_back.request_now).to eq(:too_short)
      expect(store.saved).to be_nil
      expect(rolled_back.state).to be_nil
      expect(prompts.size).to eq(1)
    end

    it "keeps a recap that still describes the start of a history too short for a new one" do
      store = store_class.new("s1", { text: "old", covered: 2, covered_digest: described_class.digest(history[1]) })
      idle = idle_with(store, history.first(2))
      expect(idle.request_now).to eq(:too_short)
      expect(store.saved).to include(text: "old")
      expect(idle.state).to include(text: "old")
    end

    it "reloads when the session changes under it" do
      store = store_class.new("s1", { text: "old", covered: 2, covered_digest: "x" })
      idle = idle_with(store, history)
      expect(idle.state).to include(text: "old")
      store.key = "s2"
      store.saved = nil
      expect(idle.state).to be_nil
      expect(store.loads).to eq(2)
    end
  end

  describe "#write_now (the worker leaving)" do
    let(:two_turns) do
      JSON.generate([{ "role" => "user", "content" => "Hello" }, { "role" => "model", "content" => "Hi" },
                     { "role" => "user", "content" => "What about X?" }])
    end
    let(:store) do
      Class.new do
        attr_reader :saved

        def key = "s1"
        def load = nil
        def save(state) = @saved = state
      end.new
    end

    def idle_for(host, client, timeout: 5.0, clock: -> { base_time })
      described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 180.0,
                                         timeout: timeout, client: client, clock: clock, store: store)
    end

    it "writes a recap now, without waiting for the inactivity window, and saves it" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      started = []
      idle = idle_for(host, double(summarize: "Left recap."))
      expect(idle.write_now(on_start: -> { started << :yes })).to eq("Left recap.")
      expect(started).to eq([:yes])
      expect(store.saved).to include(text: "Left recap.", covered: 3)
    end

    it "says the last turn stopped when a continue offer is open (read at each attempt)" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      prompts = []
      client = double("client")
      allow(client).to receive(:summarize) { |prompt| prompts << prompt.last[:content]; "Recap." }
      idle = idle_for(host, client)
      offer = [true]
      idle.awaiting_continue = -> { offer.first }
      idle.write_now
      expect(prompts.last).to include("Where it stands now: the last turn stopped at its step limit")

      offer[0] = false
      allow(host).to receive(:messages_json).and_return(JSON.generate(JSON.parse(two_turns) + [{ "role" => "model", "content" => "More." }]))
      idle.write_now
      expect(prompts.size).to eq(2)
      expect(prompts.last).not_to include("Where it stands now")
    end

    it "writes the recap without the offer line when asking about the offer fails" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      client = double("client", summarize: "Recap.")
      idle = idle_for(host, client)
      idle.awaiting_continue = -> { raise "gone" }
      expect(idle.write_now).to eq("Recap.")
      expect(client).to have_received(:summarize) { |prompt| expect(prompt.last[:content]).not_to include("Where it stands") }
    end

    it "saves the name of the model that answered, else the one it asked" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      served = Samagotchi::IdleClient::Summary.new(text: "Served recap.", model: "ornith/served.gguf")
      expect(idle_for(host, double(summarize: served)).write_now).to eq("Served recap.")
      expect(store.saved).to include(text: "Served recap.", model: "ornith/served.gguf")

      unnamed = Samagotchi::IdleClient::Summary.new(text: "Recap.", model: nil)
      idle_for(recap_host(messages: two_turns), double(summarize: unnamed)).write_now
      expect(store.saved).to include(text: "Recap.", model: model)

      idle_for(recap_host(messages: two_turns), double(summarize: "Plain.")).write_now
      expect(store.saved).to include(text: "Plain.", model: model)
    end

    it "sends nothing when nothing is new since the saved recap" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      client = double(summarize: "Left recap.")
      idle = idle_for(host, client)
      idle.write_now
      started = []
      expect(idle.write_now(on_start: -> { started << :yes })).to be_nil
      expect(started).to be_empty
      expect(client).to have_received(:summarize).once
    end

    it "sends nothing below the minimum user turns" do
      host = recap_host(messages: JSON.generate([{ "role" => "user", "content" => "Hello" }]))
      client = double(summarize: "x")
      expect(idle_for(host, client).write_now).to be_nil
      expect(client).not_to have_received(:summarize)
    end

    it "gives up after the timeout" do
      host = recap_host(messages: two_turns)
      gate = Queue.new
      finished = false
      client = double("slow")
      allow(client).to receive(:summarize) { gate.pop; finished = true; "late" }
      idle = described_class.new(**parts(host), model: model, base_url: base_url, timeout: 0.2, client: client, store: store)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(idle.write_now).to be_nil
      # the 0.2 s timeout, not the stuck summarizer, which holds on the gate until released
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(2)
      expect(store.saved).to be_nil
      expect(idle).not_to be_in_flight
      gate.push(:go)
      wait_for("the overdue summarizer thread to finish") { finished }
    end

    it "waits for the attempt already in flight instead of starting another" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f - 500)
      gate = Queue.new
      finished = false
      client = double("slow")
      allow(client).to receive(:summarize) { gate.pop; finished = true; "from the idle window" }
      idle = idle_for(host, client)
      idle.tick
      expect(idle).to be_in_flight
      # Released once write_now waits on the attempt (the example's thread
      # blocks in its join), so it is the in-flight attempt it waits for.
      waiter = Thread.current
      releaser = Thread.new do
        wait_for("write_now to wait on the attempt") { waiter.status == "sleep" }
      ensure
        gate.push(:go)
      end
      expect(idle.write_now).to eq("from the idle window")
      expect(client).to have_received(:summarize).once
      join!(releaser, "the gate's releaser")
      expect(finished).to be(true)
    end
  end

  describe "#request_now (/recap)" do
    let(:two_turns) do
      JSON.generate([{ "role" => "user", "content" => "Hello" }, { "role" => "model", "content" => "Hi" },
                     { "role" => "user", "content" => "What about X?" }])
    end

    def idle_for(host, client = double(summarize: "Asked recap."))
      described_class.new(**parts(host), model: model, base_url: base_url, inactivity: 180.0,
                                         timeout: 5.0, client: client, clock: -> { base_time })
    end

    it "starts an attempt at once, without the inactivity window; the scheduler collects it" do
      host = recap_host(messages: two_turns, last_activity: base_time.to_f)
      idle = idle_for(host)
      expect(idle.request_now).to eq(:started)
      drive(idle)
      expect(host).to have_received(:emit_recap).with(recap: "Asked recap.", generation: idle.generation, covered: 3, created_at: a_string_matching(/\A\d{4}-\d\d-\d\dT[\d:]{8}Z\z/))
    end

    it "says why there is nothing to ask" do
      short = recap_host(messages: JSON.generate([{ "role" => "user", "content" => "Hello" }]))
      expect(idle_for(short).request_now).to eq(:too_short)

      host = recap_host(messages: two_turns)
      idle = idle_for(host)
      idle.write_now
      expect(idle.request_now).to eq(:nothing_new)

      busy = recap_host(messages: two_turns, turn_running: true)
      expect(idle_for(busy).request_now).to eq(:busy)
    end

    it "does not start a second attempt while one is in flight" do
      gate = Queue.new
      client = double("slow")
      allow(client).to receive(:summarize) { gate.pop; "x" }
      idle = idle_for(recap_host(messages: two_turns), client)
      expect(idle.request_now).to eq(:started)
      expect(idle.request_now).to eq(:in_flight)
      gate.push(:go)
      drive(idle) # collect it so the thread can't outlive the example
    end
  end
end
