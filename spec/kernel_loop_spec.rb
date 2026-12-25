# frozen_string_literal: true

require "samagotchi/kernel_loop"
require_relative "support/test_kernel"
require "samagotchi/hooks"
require "samagotchi/session"
require "samagotchi/message_parts"
require "samagotchi/plugin/api"
require "samagotchi/plugin/context"
require "fileutils"
require "tmpdir"
require "support/task_dirs"
require "support/pending_input_queue"

RSpec.describe Samagotchi::KernelLoop do
  include TaskDirs

  subject(:kernel) { described_class.new(client: client) }

  let(:client) { instance_double(Samagotchi::Client) }

  around do |example|
    original_env = {
      "SAMAGOTCHI_DEFAULT_MODEL" => ENV["SAMAGOTCHI_DEFAULT_MODEL"],
      "SAMAGOTCHI_CONTEXT_STATUS" => ENV["SAMAGOTCHI_CONTEXT_STATUS"],
      "SAMAGOTCHI_CONTEXT_WINDOW_TOKENS" => ENV["SAMAGOTCHI_CONTEXT_WINDOW_TOKENS"],
      "SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN" => ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"],
      "SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS" => ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"],
      "SAMAGOTCHI_DEFAULT_MAX_TOKENS" => ENV["SAMAGOTCHI_DEFAULT_MAX_TOKENS"]
    }

    ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
    ENV.delete("SAMAGOTCHI_DEFAULT_MAX_TOKENS")

    example.run
  ensure
    original_env.each { |key, value| ENV[key] = value }
  end

  # Each run's ContextStatus estimates +values+ in turn (the last repeats).
  def stub_context_estimate(*values)
    allow(Samagotchi::ContextStatus).to receive(:new).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap { |tracker| allow(tracker).to receive(:estimate).and_return(*values) }
    end
  end

  describe "#run" do
    it "returns the model response when no tool calls are present" do
      allow(client).to receive(:complete).and_return("Hello!")
      expect(kernel.run([{ role: "user", content: "hi" }]).output).to eq("Hello!")
    end

    it "a stream callback, a hook fire or a context window lookup that raises doesn't break the turn and is logged" do
      allow(Samagotchi::Log).to receive(:warn)
      registry = Samagotchi::Hooks::Registry.new
      allow(registry).to receive(:fire).and_raise(IOError, "registry gone")
      allow(client).to receive(:complete).and_return("Hello!")

      loop = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry))
      result = loop.run([{ role: "user", content: "hi" }], on_stream_event: ->(_e) { raise IOError, "client gone" })

      expect(result.output).to eq("Hello!")
      allow(Samagotchi::ContextWindow).to receive(:resolve).and_raise(IOError, "window gone")
      expect(loop.tool_host.tool_output_window).to be_nil
      expect(Samagotchi::Log).to have_received(:warn).with(:turn, "stream_event_callback_failed", hash_including(msg: "client gone"))
      expect(Samagotchi::Log).to have_received(:warn).with(:hooks, "hook_fire_failed", hash_including(msg: "registry gone"))
      expect(Samagotchi::Log).to have_received(:warn).with(:model, "context_window_unresolved", hash_including(msg: "window gone"))
    end

    it "gives after_generation a frozen copy of the conversation as sent" do
      registry = Samagotchi::Hooks::Registry.new
      seen = []
      registry.register(:after_generation) { |event| seen << event[:messages] }
      allow(client).to receive(:complete).and_return("Hello!")

      described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry)).run([{ role: "user", content: "hi" }])

      expect(seen).to eq([[{ role: "user", content: "hi" }]])
      expect(seen.first).to be_frozen
    end

    it "fires before_generation before :generation_started, so the hook's wait isn't the generation's" do
      registry = Samagotchi::Hooks::Registry.new
      events = []
      seen = []
      registry.register(:before_generation) { |event| seen << [event[:iteration], events.map { |e| e[:type] }] }
      allow(client).to receive(:complete).and_return("Hello!")

      described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry)).run([{ role: "user", content: "hi" }],
                                                                                                              on_stream_event: ->(e) { events << e })

      expect(seen.first.first).to eq(1)
      expect(seen.first.last).not_to include(:generation_started)
      expect(events.map { |e| e[:type] }).to include(:generation_started)
    end

    it "starts no generation for a turn cancelled from inside the before_generation hook" do
      controller = Samagotchi::CancellationController.new
      registry = Samagotchi::Hooks::Registry.new
      registry.register(:before_generation) { |_event| controller.cancel! }
      allow(client).to receive(:complete).and_return("never")
      events = []

      result = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry))
                              .run([{ role: "user", content: "hi" }], on_stream_event: ->(e) { events << e },
                                                                      cancel_controller: controller)

      expect(result).to be_canceled
      expect(events.map { |e| e[:type] }).not_to include(:generation_started)
    end

    it "holds the built-in tools and nothing else until it is given services; #attach swaps them all at once" do
      expect(kernel.tool_host.services).to eq(Samagotchi::ToolHost::Services.none)
      expect(kernel.tool_host.tools).to be(Samagotchi::Tools::Builtins.default)
      expect(kernel.tool_host.hooks).to be_nil

      registry = Samagotchi::Hooks::Registry.new
      store = Samagotchi::ReminderStore.new
      kernel.tool_host.attach(Samagotchi::ToolHost::Services.none(hooks: registry, reminder_store: store))

      expect([kernel.tool_host.hooks, kernel.tool_host.reminder_store, kernel.tool_host.guardrail_gate]).to eq([registry, store, nil])
    end

    it "asks the generation guard before before_generation; a guard that cancels starts no generation" do
      controller = Samagotchi::CancellationController.new
      order = []
      registry = Samagotchi::Hooks::Registry.new
      registry.register(:before_generation) { |_event| order << :hook }
      allow(client).to receive(:complete).and_return("never")
      guard = lambda { |_context|
        order << :guard
        controller.cancel!
      }
      kernel = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(hooks: registry, generation_guard: guard))

      result = kernel.run([{ role: "user", content: "hi" }], cancel_controller: controller)

      expect(order).to eq(%i[guard hook])
      expect(result).to be_canceled
      expect(client).not_to have_received(:complete)
    end

    it "keeps image refs on the conversation it returns" do
      ref = { file: "images/0123456789abcdef.png", mime: "image/png", width: 3, height: 2, name: "a.png", source: "user" }
      allow(client).to receive(:complete).and_return("hello")
      result = kernel.run([{ role: "user", content: "look", images: [ref] }])
      expect(result.conversation.first).to eq({ role: "user", content: "look", images: [ref] })
    end

    it "does not mutate the original messages array" do
      original = [{ role: "user", content: "hi" }]
      allow(client).to receive(:complete).and_return("hello")
      kernel.run(original)
      expect(original.length).to eq(1)
    end

    it "dispatches a canonical execute call and continues the loop" do
      responses = [
        %(<|tool_call>call:execute{command: "ruby -e 'puts 7'"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete).and_return(*responses)
      result = kernel.run([{ role: "user", content: "run ruby" }])
      expect(result.output).to eq("done")
      expect(result.tool_activity).to include(
        action: "running command",
        tool: "execute",
        params: "command=\"ruby -e 'puts 7'\"",
        title: "ruby -e 'puts 7'",
        status: "ok"
      )
    end

    describe "a bash call (aliased to execute at parse time)" do
      it "runs the execute handler, whose guardrail rules see it" do
        seen = []
        rules = Samagotchi::Guardrails::Rules.parse(
          [{ "id" => "no-rm", "tool" => "execute", "command" => "rm", "verdict" => "deny" }], source: "spec"
        )
        gate = Class.new do
          define_method(:seen) { @seen }
          def evaluate(call, context:, iteration:, params:)
            @seen << { tool: call[:name], command: call[:content] }
            verdict = Samagotchi::Guardrails::Verdict.new(call: call)
            verdict.targets = Samagotchi::Guardrails::Targets.for(call, Samagotchi::Guardrails::Context.new)
            Samagotchi::Guardrails::Rules.new(@rules).check(verdict)
            verdict
          end
        end.new.tap { |g| g.instance_variable_set(:@seen, seen); g.instance_variable_set(:@rules, rules) }
        attach_services(kernel.tool_host, gate: gate)

        responses = [
          %(<|tool_call>call:bash{command: "rm -rf nope"}<tool_call|>),
          "done"
        ]
        allow(client).to receive(:complete).and_return(*responses)
        result = kernel.run([{ role: "user", content: "clean" }])

        expect(result.output).to eq("done")
        expect(gate.seen.map { |c| c[:tool] }).to eq(%w[execute])
        event = result.tool_activity.find { |e| e[:tool] == "execute" }
        expect(event).to include(status: "blocked", called_as: "bash")
      end

      it "keeps the model's spelling on the activity event and logs it" do
        allow(Samagotchi::Log).to receive(:info)
        responses = [
          %(<|tool_call>call:bash{command: "echo aliased"}<tool_call|>),
          "done"
        ]
        allow(client).to receive(:complete).and_return(*responses)
        result = kernel.run([{ role: "user", content: "say" }])

        expect(result.tool_activity.first).to include(tool: "execute", called_as: "bash")
        expect(Samagotchi::Log).to have_received(:info)
          .with(:turn, "tool_alias", name: "bash", as: "execute")
      end
    end

    it "turns a tool's bytes that aren't UTF-8 into ? and continues; the session saves and reloads" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:execute{command: "printf 'ok\\377\\376'"}<tool_call|>) : "done"
      end
      events = []
      result = kernel.run([{ role: "user", content: "print bytes" }], on_stream_event: ->(e) { events << e })

      expect(result.output).to eq("done")
      completed = events.find { |e| e[:type] == :tool_call_completed }
      expect(completed[:output]).to include("ok??")
      expect(JSON.generate(completed)).to include("ok??")
      expect(prompts[1]).to include("ok??")

      Dir.mktmpdir("kernel-utf8") do |dir|
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: dir)
        session.messages.concat(result.conversation)
        session.save(state_dir: dir)
        loaded = Samagotchi::Session.load(session.id, state_dir: dir)
        expect(loaded.messages.map { |m| m[:content].to_s }.join).to include("ok??")
      end
    end

    it "captures concise tool activity with error status when a tool returns an error" do
      responses = [
        %(<|tool_call>call:read{path: "/definitely/missing/file.txt"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete).and_return(*responses)
      result = kernel.run([{ role: "user", content: "read missing" }])

      expect(result.output).to eq("done")
      expect(result.tool_activity).to include(hash_including(action: "reading file", tool: "read", status: "error"))
    end

    it "truncates long command previews in tool activity" do
      long_command = "echo #{"x" * 120}"
      responses = [
        %(<|tool_call>call:execute{command: "#{long_command}"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete).and_return(*responses)

      result = kernel.run([{ role: "user", content: "run long command" }])
      params = result.tool_activity.find { |event| event[:tool] == "execute" }[:params]

      expect(params).to start_with("command=\"")
      expect(params).to end_with("…\"")
    end

    it "injects tool results as a <|tool_response> block in the follow-up prompt" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>) : "done"
      end
      kernel.run([{ role: "user", content: "check" }])
      expect(prompts[1]).to include("<|tool_response>")
      expect(prompts[1]).to include("response:execute{value:")
    end

    it "saves a plugin tool's params line on its result (tool_params), and the next prompt leaves it out" do
      registry = Samagotchi::Tools::Builtins.registry
      registry.register("save_note", schema: { parameters: { properties: {} } }, handler: ->(*) { "saved" },
                                     source: "sample-plugin", preview: ->(call) { "PREVIEW:#{call[:args]["path"]}" },
                                     label: "notes: save",
                                     refs: ->(_call) { [{ kind: "issue", target: { id: "NOTE-7" } }] })
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        next "done" if prompts.length > 1

        %(<|tool_call>call:execute{command: "echo hi"}<tool_call|><|tool_call>call:save_note{path:<|"|>w.md<|"|>}<tool_call|>)
      end
      result = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(tools: registry)).run([{ role: "user", content: "check" }])
      tool_response = result.conversation.find { |message| message[:role] == "tool_response" }
      expect(tool_response[:tool_params]).to eq([nil, "PREVIEW:w.md"])
      expect(tool_response[:tool_labels]).to eq([nil, "notes: save"])
      expect(tool_response[:tool_refs]).to eq([nil, [{ kind: "issue", target: { id: "NOTE-7" }, actions: [] }]])
      expect(prompts[1]).not_to include("PREVIEW")
      expect(prompts[1]).not_to include("notes: save")
      expect(prompts[1]).not_to include("NOTE-7")
    end

    it "gives a plugin tool's two-arg refs: and its handler (ctx.tool_id) the run's own tool id" do
      registry = Samagotchi::Tools::Builtins.registry
      ctx = Samagotchi::Plugin::Context.new(bundle: "notes", label: "notes", settings: {},
                                            host: Samagotchi::Plugin::Host.new(session_id: -> {}, cwd: -> {}))
      spec = Samagotchi::Plugin::ToolSpec.build("save_note", "save", refs: ->(_args, id) { [{ kind: "issue", target: { id: "N-#{id}" } }] }) do |_args, c|
        "saved under #{c.tool_id}"
      end
      registry.register("save_note", source: "notes", **spec.entry_fields(ctx))
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length > 1 ? "done" : %(<|tool_call>call:save_note{}<tool_call|><|tool_call>call:save_note{}<tool_call|>)
      end
      result = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(tools: registry)).run([{ role: "user", content: "check" }])
      tool_response = result.conversation.find { |message| message[:role] == "tool_response" }
      ids = tool_response[:tool_ids]
      expect(ids.uniq.length).to eq(2)
      expect(tool_response[:tool_refs].map { |refs| refs.first.dig(:target, :id) }).to eq(ids.map { |id| "N-#{id}" })
      expect(ids.map { |id| prompts[1].include?("saved under #{id}") }).to eq([true, true])
      expect(ctx.tool_id).to be_nil
    end

    it "saves what an edit/write changed on its result (tool_diffs, one per call), read back after a reload" do
      Dir.mktmpdir("kernel-diffs") do |dir|
        path = File.join(dir, "notes.txt")
        File.write(path, "one\ntwo\n")
        prompts = []
        allow(client).to receive(:complete) do |prompt|
          prompts << prompt
          next "done" if prompts.length > 1

          %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>) +
            %(<|tool_call>call:write{path:<|"|>#{path}<|"|>,content:<|"|>one\nTWO\n<|"|>}<tool_call|>)
        end
        result = kernel.run([{ role: "user", content: "check" }])
        tool_response = result.conversation.find { |message| message[:role] == "tool_response" }
        expect(tool_response[:tool_diffs]).to eq(
          [nil, { text: "@@ -1,2 +1,2 @@\n one\n-two\n+TWO", added: 1, removed: 1, truncated: false, new_file: false }]
        )
        expect(prompts[1]).not_to include("@@")

        session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: dir)
        session.messages.concat(result.conversation)
        session.save(state_dir: dir)
        messages = Samagotchi::Session.load(session.id, state_dir: dir).messages
        model = messages.find { |m| m[:content].to_s.include?("call:write") }
        tools = Samagotchi::MessageParts.for_message(model, messages.select { |m| m[:role] == "tool_response" })[:tools]
        expect(tools.map { |t| t[:tool] }).to eq(%w[execute write])
        expect(tools.first).not_to have_key(:diff)
        expect(tools.last[:diff]).to include("added" => 1, "removed" => 1, "text" => "@@ -1,2 +1,2 @@\n one\n-two\n+TWO")
      end
    end

    it "saves a file run's stamp on its result (tool_stamps, one per call), and the next prompt leaves it out" do
      Dir.mktmpdir("kernel-stamps") do |dir|
        path = File.join(dir, "notes.txt")
        File.write(path, "one\ntwo\n")
        prompts = []
        allow(client).to receive(:complete) do |prompt|
          prompts << prompt
          next "done" if prompts.length > 1

          %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>) +
            %(<|tool_call>call:read{path:<|"|>#{path}<|"|>}<tool_call|>)
        end
        result = kernel.run([{ role: "user", content: "check" }])
        tool_response = result.conversation.find { |message| message[:role] == "tool_response" }
        expect(tool_response[:tool_stamps]).to match([nil, include(path: path, size: 8)])
        expect(prompts[1]).not_to include("mtime_ns")
      end
    end

    # A turn a worker died in, as TurnCheckpoint left it (the finished
    # steps, a merged line, a call whose results never came) and
    # TurnCheckpoint.settle ended it, then the next prompt: Gemma 4 and Qwen
    # both format it, and the next turn runs on it.
    {
      "Gemma 4" => [nil, %(<|tool_call>call:execute{command: "ls"}<tool_call|>), %(<|tool_call>call:read{path: "x"}<tool_call|>)],
      "Qwen 3.6" => [:qwen36, "<tool_call>\n<function=execute>\n<parameter=command>\nls\n</parameter>\n</function>\n</tool_call>",
                     "<tool_call>\n<function=read>\n<parameter=path>\nx\n</parameter>\n</function>\n</tool_call>"]
    }.each do |label, (profile, first_call, cut_call)|
      it "formats a checkpointed, settled turn for #{label} and runs the next turn on it" do
        looped = profile ? described_class.new(client: client, profile: Samagotchi::ModelProfile.public_send(profile)) : kernel
        note = Samagotchi::TurnNote.cancelled(:worker_stopped, seconds: 20)
        history = [{ role: "user", content: "task" }, { role: "model", content: first_call },
                   { role: "tool_response", content: "[execute]\nfiles-listed" },
                   { role: "user", kind: "input", source: "chi_send", content: "also this" },
                   { role: "model", content: cut_call }, note, { role: "user", content: "go on" }]
        prompts = []
        allow(client).to receive(:complete) do |prompt, **|
          prompts << prompt
          "done"
        end

        result = looped.run(history)

        expect(result.output).to eq("done")
        expect(prompts.first).to include("files-listed", "also this", "cancelled (worker-stopped)", "go on")
        expect(prompts.first.index("cancelled (worker-stopped)")).to be < prompts.first.index("go on")
      end
    end

    it "adds no tool_diffs when no call changed a file" do
      allow(client).to receive(:complete).and_return(%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done")
      tool_response = kernel.run([{ role: "user", content: "check" }]).conversation.find { |m| m[:role] == "tool_response" }
      expect(tool_response).not_to have_key(:tool_diffs)
    end

    it "gives each call of a batch its own id (tool_ids), going on from the last turn's, and never prompts them" do
      prompts = []
      calls = %(<|tool_call>call:execute{command: "echo a"}<tool_call|><|tool_call>call:execute{command: "echo b"}<tool_call|>)
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length.odd? ? calls : "done"
      end

      first = kernel.run([{ role: "user", content: "check" }])
      second = kernel.run(first.conversation + [{ role: "user", content: "again" }])

      ids = second.conversation.select { |m| m[:role] == "tool_response" }.map { |m| m[:tool_ids] }
      expect(ids).to eq([%w[t1 t2], %w[t3 t4]])
      prompts.each { |prompt| expect(prompt).not_to match(/\bt[1-4]\b/) }
    end

    it "adds no tool_params for built-in calls" do
      allow(client).to receive(:complete).and_return(%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done")
      tool_response = kernel.run([{ role: "user", content: "check" }]).conversation.find { |m| m[:role] == "tool_response" }
      expect(tool_response).not_to have_key(:tool_params)
      expect(tool_response).not_to have_key(:tool_labels)
    end

    it "escapes literal control tokens in tool results before reinserting them into the next prompt" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:execute{command: "ruby -e 'puts %q(<turn|>); puts %q(<|tool_response>)'"}<tool_call|>) : "done"
      end

      kernel.run([{ role: "user", content: "check" }])

      expect(prompts[1]).to include("[[SAMAGOTCHI_LITERAL_TURN_END]]")
      expect(prompts[1]).to include("[[SAMAGOTCHI_LITERAL_TOOL_RESPONSE_OPEN]]")
      expect(prompts[1]).not_to include("stdout:\n<turn|>\n<|tool_response>")
    end

    it "emits a :context_status stream event when entering a tracked threshold bucket" do
      prompts = []
      events = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        "ok"
      end
      stub_context_estimate(
        window_tokens: 256_000,
        estimated_used_tokens: 90_000,
        estimated_remaining_tokens: 166_000,
        estimated_pct: 35.2
      )

      result = kernel.run([{ role: "user", content: "hello" }], on_stream_event: ->(e) { events << e })
      status_events = events.select { |e| e[:type] == :context_status }

      expect(status_events.size).to eq(1)
      expect(status_events.first[:status]).to include("CONTEXT_STATUS")
      expect(status_events.first[:status]).to include("bucket=20plus")
      expect(status_events.first[:bucket]).to eq("20plus")
      # The model no longer receives the telemetry in the prompt, and 20plus
      # asks it for no change: no line for it either.
      expect(prompts.first).not_to include("CONTEXT_STATUS")
      expect(prompts.first).not_to include("[CONTEXT:")
      expect(result.conversation.none? { |m| m[:kind] == "context" }).to be(true)
      expect(result.context_status).to include(est_pct: 35.2, bucket: "20plus")
    end

    it "emits :context_status on every request" do
      prompts = []
      events = []
      responses = [
        %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        responses.shift
      end
      stub_context_estimate(
        {
          window_tokens: 256_000,
          estimated_used_tokens: 30_000,
          estimated_remaining_tokens: 226_000,
          estimated_pct: 11.7
        },
        {
          window_tokens: 256_000,
          estimated_used_tokens: 140_000,
          estimated_remaining_tokens: 116_000,
          estimated_pct: 54.6
        }
      )

      kernel.run([{ role: "user", content: "check" }], on_stream_event: ->(e) { events << e })
      status_events = events.select { |e| e[:type] == :context_status }

      # Every request streams the estimate now (the web/TUI never miss it),
      # so both iterations emit. The model's own line still rides the rise:
      # only the second (40plus) request carries it, so the first prompt is
      # clean of it.
      expect(status_events.size).to eq(2)
      expect(status_events.map { |e| e[:status] }).to all(include("CONTEXT_STATUS"))
      expect(status_events.first[:status]).to include("bucket=under20")
      expect(status_events.last[:status]).to include("bucket=40plus")
      expect(prompts[0]).not_to include("[CONTEXT:")
      expect(prompts[1]).to include("[CONTEXT:")
    end

    describe "the status line's context value (Result#context_status)" do
      let(:under_twenty) do
        { window_tokens: 10_000, estimated_used_tokens: 500, estimated_remaining_tokens: 9_500, estimated_pct: 5.0 }
      end

      it "is there under the first threshold, with an event but no line for the model" do
        events = []
        prompts = []
        allow(client).to receive(:complete) do |prompt|
          prompts << prompt
          "ok"
        end
        stub_context_estimate(under_twenty)

        result = kernel.run([{ role: "user", content: "hello" }], on_stream_event: ->(e) { events << e })

        expect(result.context_status).to eq(est_pct: 5.0, bucket: "under20")
        # The estimate now streams on every request (so the chip is never
        # missing), but the model gets no [CONTEXT: line under the first
        # threshold (there is no rise into a guidance bucket).
        expect(events.any? { |e| e[:type] == :context_status }).to be(true)
        expect(prompts.first).not_to include("[CONTEXT:")
      end

      it "is there on a turn that stays in the bucket of the last one" do
        allow(client).to receive(:complete).and_return("ok")
        stub_context_estimate(under_twenty.merge(estimated_pct: 35.0))
        first = kernel.run([{ role: "user", content: "hello" }])
        conversation = first.conversation + [{ role: "user", content: "again" }]

        second = kernel.run(conversation)

        expect(second.context_status).to eq(est_pct: 35.0, bucket: "20plus")
      end

      it "counts the answer from the server's final counts" do
        ENV["SAMAGOTCHI_CONTEXT_WINDOW_TOKENS"] = "10000"
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          kwargs[:on_chunk].call(content: "ok", payload: { "content" => "ok" })
          kwargs[:on_chunk].call(content: "", payload: { "stop" => true, "tokens_evaluated" => 1_000, "tokens_predicted" => 200 })
          "ok"
        end
        stub_context_estimate(under_twenty)

        result = kernel.run([{ role: "user", content: "hello" }])

        expect(result.context_status).to eq(est_pct: 12.0, bucket: "under20")
      end

      it "does not reuse an earlier generation's counts for one that reports none" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "", payload: { "tokens_evaluated" => 3_000, "tokens_predicted" => 1_000 })
            %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>)
          else
            kwargs[:on_chunk].call(content: "done", payload: { "content" => "done" })
            "done"
          end
        end
        stub_context_estimate(under_twenty, under_twenty.merge(estimated_pct: 7.5))

        result = kernel.run([{ role: "user", content: "check" }])

        expect(result.context_status).to eq(est_pct: 7.5, bucket: "under20")
      end

      it "drops a failed attempt's counts when the request is retried" do
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          kwargs[:on_chunk].call(content: "", payload: { "tokens_evaluated" => 9_000, "tokens_predicted" => 500 })
          kwargs[:on_retry].call(attempt: 1)
          kwargs[:on_chunk].call(content: "ok", payload: { "content" => "ok" })
          "ok"
        end
        stub_context_estimate(under_twenty)

        result = kernel.run([{ role: "user", content: "hello" }])

        expect(result.context_status).to eq(est_pct: 5.0, bucket: "under20")
      end

      it "is nil with context.status off" do
        ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "0"
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          kwargs[:on_chunk].call(content: "", payload: { "tokens_evaluated" => 1_000, "tokens_predicted" => 200 })
          "ok"
        end
        stub_context_estimate(under_twenty)

        expect(kernel.run([{ role: "user", content: "hello" }]).context_status).to be_nil
      end
    end

    describe "a generation whose stream drops mid-answer" do
      # A RetryExhausted like LLM::HTTP raises once a stream that already
      # showed something fails (a dropped socket, Net::ReadTimeout): see
      # lib/samagotchi/llm/http.rb ("a retry would repeat output").
      def dropped(last_error = Net::ReadTimeout.new("Net::ReadTimeout with #<TCPSocket>"))
        Samagotchi::LLM::RetryExhausted.new(attempts: 1, last_error: last_error, label: "llama.cpp")
      end

      # A streamed answer that dies partway: a chunk arrives, then the error.
      def dropping(partial = "half an ans", error: dropped)
        lambda do |on_chunk:, **|
          on_chunk.call(content: partial, payload: {})
          raise error
        end
      end

      # A KernelLoop whose ask-again backoff doesn't actually sleep.
      def drop_kernel(**opts)
        described_class.new(client: client, sleeper: ->(_seconds) {}, **opts)
      end

      it "asks again for the same step and reports it as generation_retrying" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "half an ans", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "the whole answer", payload: {})
          "the whole answer"
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("the whole answer")
        expect(calls).to eq(2)
        expect(events.find { |e| e[:type] == :generation_retrying })
          .to include(iteration: 1, attempt: 1, max_retries: 2,
                      error_class: "Samagotchi::LLM::RetryExhausted",
                      error_message: include("Net::ReadTimeout"), restarted: true)
        expect(events.find { |e| e[:type] == :generation_completed }).to include(content_length: 16)
      end

      it "asks again only when something was streamed: a drop after nothing never retries" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          raise dropped if calls == 1

          kwargs[:on_chunk].call(content: "the whole answer", payload: {})
          "the whole answer"
        end
        events = []
        expect do
          drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })
        end.to raise_error(Samagotchi::LLM::RetryExhausted)

        expect(calls).to eq(1)
        expect(events).not_to include(a_hash_including(type: :generation_retrying))
      end

      it "asks again only when something was streamed: a reasoning-only drop counts as shown" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "[|think|]a thought", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "the whole answer", payload: {})
          "the whole answer"
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("the whole answer")
        expect(calls).to eq(2)
        expect(events.any? { |e| e[:type] == :generation_retrying }).to be true
      end

      it "asks again when a drop follows a held-back partial marker" do
        # "a " shows (text), then "<" is held back as a possible open marker
        # (shown=false); the buggy per-chunk overwrite would clear the flag
        # and the drop would not ask again.
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "a ", payload: {})
            kwargs[:on_chunk].call(content: "<", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "the whole answer", payload: {})
          "the whole answer"
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("the whole answer")
        expect(calls).to eq(2)
        expect(events.any? { |e| e[:type] == :generation_retrying }).to be true
      end

      it "rebuilds the splitter on a drop inside a tool call: the restarted prose shows as text" do
        # The splitter `generate` builds is shared across the ask-again; a
        # drop mid tool call leaves it inside the block, so the restarted
        # stream's prose would be swallowed as tool-call body.
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "<|tool_call>", payload: {})
            kwargs[:on_chunk].call(content: "call:foo", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "The answer is ready", payload: {})
          "The answer is ready"
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("The answer is ready")
        expect(calls).to eq(2)
        # The restarted prose streamed into the text lane (not dropped).
        expect(events.select { |e| e[:type] == :generation_chunk && e[:text] == "The answer is ready" }).not_to be_empty
      end

      it "waits the retry backoff (retry.base_delay, doubling) before each ask-again, as next_delay" do
        sleeps = []
        calls = 0
        kernel = described_class.new(client: client, sleeper: ->(s) { sleeps << s })
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls <= 2
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "the whole answer", payload: {})
          "the whole answer"
        end
        events = []
        result = kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("the whole answer")
        expect(events.select { |e| e[:type] == :generation_retrying }.map { |e| e[:next_delay] }).to eq([0.5, 1.0])
        expect(sleeps.sum).to be_within(0.001).of(1.5)
      end

      it "stops waiting when the turn is canceled during the backoff, and asks nothing more" do
        controller = Samagotchi::CancellationController.new
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          raise dropped
        end
        canceling = described_class.new(client: client, sleeper: ->(_s) { controller.cancel! })
        events = []
        result = canceling.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e },
                                 cancel_controller: controller)

        expect(result).to be_canceled
        expect(calls).to eq(1)
      end

      it "fires generation_started and the before/after_generation hooks once per step, not per attempt" do
        registry = Samagotchi::Hooks::Registry.new
        fired = []
        registry.register(:before_generation) { |event| fired << [:before, event[:iteration]] }
        registry.register(:after_generation) { |event| fired << [:after, event[:response]] }
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          if calls == 1
            kwargs[:on_chunk].call(content: "half", payload: {})
            raise dropped
          end
          kwargs[:on_chunk].call(content: "ok", payload: {})
          "ok"
        end
        events = []
        result = drop_kernel(services: Samagotchi::ToolHost::Services.none(hooks: registry)).run([{ role: "user", content: "go" }],
                                                                                                 on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("ok")
        expect(fired).to eq([[:before, 1], [:after, "ok"]])
        expect(events.count { |e| e[:type] == :generation_started }).to eq(1)
      end

      it "gives each step its own two ask-agains" do
        script = [
          ->(kwargs) { kwargs[:on_chunk].call(content: "x", payload: {}); raise dropped },
          ->(kwargs) { kwargs[:on_chunk].call(content: "x", payload: {}); raise dropped },
          lambda { |kwargs|
            kwargs[:on_chunk].call(content: "", payload: {})
            "<|tool_call>call:execute{command: \"true\"}<tool_call|>"
          },
          ->(kwargs) { kwargs[:on_chunk].call(content: "x", payload: {}); raise dropped },
          ->(kwargs) { kwargs[:on_chunk].call(content: "x", payload: {}); raise dropped },
          ->(kwargs) { kwargs[:on_chunk].call(content: "done", payload: {}); "done" }
        ]
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          step = script[calls]
          calls += 1
          step.call(kwargs)
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e })

        expect(result.output).to eq("done")
        expect(events.select { |e| e[:type] == :generation_retrying }.map { |e| [e[:iteration], e[:attempt]] })
          .to eq([[1, 1], [1, 2], [2, 1], [2, 2]])
      end

      it "asks again at most retry.max times: none with retry.max 0, so the turn fails on the drop" do
        with_env("SAMAGOTCHI_RETRY_MAX" => "0") do
          calls = 0
          allow(client).to receive(:complete) do |_prompt, **kwargs|
            calls += 1
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise dropped
          end
          expect { drop_kernel.run([{ role: "user", content: "go" }]) }.to raise_error(Samagotchi::LLM::RetryExhausted)
          expect(calls).to eq(1)
        end
      end

      it "asks again once with retry.max 1" do
        with_env("SAMAGOTCHI_RETRY_MAX" => "1") do
          calls = 0
          allow(client).to receive(:complete) do |_prompt, **kwargs|
            calls += 1
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise dropped
          end
          events = []
          expect { drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e }) }
            .to raise_error(Samagotchi::LLM::RetryExhausted)
          expect(calls).to eq(2)
          expect(events.select { |e| e[:type] == :generation_retrying }.map { |e| e[:max_retries] }).to eq([1])
        end
      end

      it "gives up after two retries, failing the turn with the last error" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          raise dropped
        end
        error = nil
        expect { drop_kernel.run([{ role: "user", content: "go" }]) }.to raise_error(Samagotchi::LLM::RetryExhausted) do |raised|
          error = raised
        end

        expect(error.summary).to include("Net::ReadTimeout")
        expect(calls).to eq(3)
        # Every request counts, not only the last one's transport attempts.
        expect(error.attempts).to eq(3)
        expect(error.summary).to include("after 3 attempts")
        expect(error.message).to start_with("llama.cpp request failed after 3 attempts: Net::ReadTimeout")
      end

      it "asks a stalled stream (StreamStalled) again like a drop, then fails with it, its attempts summed" do
        stalled = Samagotchi::LLM::StreamStalled.new(limit: 2, host: "llama.cpp")
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          raise stalled
        end
        events = []
        error = nil
        expect { drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e }) }
          .to raise_error(Samagotchi::LLM::StreamStalled) { |raised| error = raised }

        expect(calls).to eq(3)
        expect(events.select { |e| e[:type] == :generation_retrying }.map { |e| [e[:attempt], e[:restarted]] })
          .to eq([[1, true], [2, true]])
        expect(error.attempts).to eq(3)
        expect(error.limit).to eq(2)
        expect(error.message).to eq("llama.cpp: the model's stream stalled: no output for 2s")
        expect(error.summary).to start_with("the model's stream stalled on host llama.cpp: no output for 2s " \
                                            "(stream_idle_timeout), after 3 attempts;")
      end

      it "counts the drops' requests in a different error that ends the step (a 503)" do
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          raise dropped if calls == 1

          kwargs[:on_chunk].call(content: "x", payload: {})
          raise Samagotchi::LLM::ServerError.new("llama.cpp: HTTP 503: boom", host: "llama.cpp", status: 503,
                                                                                     retryable: true)
        end
        expect { drop_kernel.run([{ role: "user", content: "go" }]) }
          .to raise_error(Samagotchi::LLM::ServerError) { |error| expect(error.attempts).to eq(2) }
        expect(calls).to eq(2)
      end

      it "does not ask again when nothing was streamed yet, nor after a first-token timeout or a refusal" do
        cases = {
          nothing_streamed: ->(_kwargs) { raise dropped },
          first_token_timeout: lambda { |kwargs|
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise Samagotchi::LLM::FirstTokenTimeout.new(limit: 120, host: "llama.cpp")
          },
          refused: lambda { |kwargs|
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise Samagotchi::LLM::ConnectionRefused.new(host: "llama.cpp", address: "h:8080")
          },
          provider_status: lambda { |kwargs|
            kwargs[:on_chunk].call(content: "x", payload: {})
            raise Samagotchi::LLM::ServerError.new("llama.cpp: HTTP 503: boom", host: "llama.cpp", status: 503,
                                                                                       retryable: true)
          }
        }
        cases.each do |name, step|
          calls = 0
          allow(client).to receive(:complete) do |_prompt, **kwargs|
            calls += 1
            step.call(kwargs)
          end
          expect do
            drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(_e) {})
          end.to raise_error(Samagotchi::LLM::ProviderError), "expected #{name} to fail as before"
          expect(calls).to eq(1), "expected #{name} not to be retried"
        end
      end

      it "ends canceled, not failed, when the cancel lands as the stream drops" do
        controller = Samagotchi::CancellationController.new
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          controller.cancel!
          raise dropped
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e },
                                 cancel_controller: controller)

        expect(result).to be_canceled
        expect(calls).to eq(1)
      end

      it "does not ask again after a cancel" do
        controller = Samagotchi::CancellationController.new
        calls = 0
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          calls += 1
          kwargs[:on_chunk].call(content: "x", payload: {})
          controller.cancel!
          raise Samagotchi::Client::RequestCancelled, controller.reason
        end
        events = []
        result = drop_kernel.run([{ role: "user", content: "go" }], on_stream_event: ->(e) { events << e },
                                 cancel_controller: controller)
        expect(result).to be_canceled
        # The retry would have hit the adapter again; only the cancel's one ran.
        expect(calls).to eq(1)
      end
    end

    it "leaves the model a line on a rise into a bucket that asks for a change, in the prompt from that request on" do
      prompts = []
      responses = [%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done"]
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        responses.shift
      end
      stub_context_estimate(
        { window_tokens: 256_000, estimated_used_tokens: 30_000, estimated_remaining_tokens: 226_000, estimated_pct: 11.7 },
        { window_tokens: 256_000, estimated_used_tokens: 140_000, estimated_remaining_tokens: 116_000, estimated_pct: 54.6 }
      )

      result = kernel.run([{ role: "user", content: "check" }])

      line = "[CONTEXT: about 55% of the context window is in use (estimated; bucket=40plus). context moderate"
      expect(prompts[0]).not_to include("[CONTEXT:")
      expect(prompts[1]).to include(line)
      lines = result.conversation.select { |m| m[:kind] == "context" }
      expect(lines.size).to eq(1)
      expect(lines.first).to include(role: "system")
      expect(lines.first[:content]).to start_with(line).and end_with("]")
      # After the tool result, before the reply it led to.
      expect(result.conversation.index(lines.first)).to eq(result.conversation.length - 2)
    end

    it "leaves no line on a fall, nor again for the bucket a resumed session's line already names" do
      responses = [%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done"]
      allow(client).to receive(:complete) { responses.shift }
      stub_context_estimate(
        { window_tokens: 256_000, estimated_used_tokens: 160_000, estimated_remaining_tokens: 96_000, estimated_pct: 62.0 },
        { window_tokens: 256_000, estimated_used_tokens: 120_000, estimated_remaining_tokens: 136_000, estimated_pct: 45.0 }
      )

      result = kernel.run([{ role: "user", content: "check" }])
      lines = result.conversation.select { |m| m[:kind] == "context" }
      expect(lines.map { |m| m[:content] }).to contain_exactly(a_string_including("bucket=60plus"))

      responses = ["done again"]
      stub_context_estimate(
        { window_tokens: 256_000, estimated_used_tokens: 160_000, estimated_remaining_tokens: 96_000, estimated_pct: 62.0 }
      )
      again = kernel.run(result.conversation + [{ role: "user", content: "more" }])
      expect(again.conversation.count { |m| m[:kind] == "context" }).to eq(1)
    end

    it "leaves no line with the context status off" do
      ENV["SAMAGOTCHI_CONTEXT_STATUS"] = "false"
      allow(client).to receive(:complete).and_return("done")
      stub_context_estimate(
        { window_tokens: 256_000, estimated_used_tokens: 160_000, estimated_remaining_tokens: 96_000, estimated_pct: 62.0 }
      )

      result = kernel.run([{ role: "user", content: "check" }])

      expect(result.conversation.none? { |m| m[:kind] == "context" }).to be(true)
    end

    it "prefers real server usage over the synthetic estimate when available" do
      prompts = []
      events = []
      responses = [
        %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete) do |prompt, **kwargs|
        prompts << prompt
        kwargs[:on_chunk]&.call(
          content: responses.first,
          payload: { "usage" => { "prompt_tokens" => 120_000, "completion_tokens" => 80 }, "n_ctx" => 256_000 }
        )
        responses.shift
      end

      kernel.run([{ role: "user", content: "check" }], on_stream_event: ->(e) { events << e })
      status_events = events.select { |e| e[:type] == :context_status }

      expect(status_events.size).to eq(2)
      # The estimate streams on the first request (no server count yet),
      # then real server usage on the second request, once the first
      # generation reported it — that is the "prefers real server usage"
      # payoff.
      expect(status_events.map { |e| e[:usage][:source] }).to eq(%w[estimate server])
      # The server count plus the tool call and result appended since.
      expect(status_events.last[:status][/est_used_tokens=(\d+)/, 1].to_i).to be_between(120_001, 120_100)
      expect(status_events.last[:status]).to include("bucket=40plus")
      # The events stream on every request; the model's own line rides only
      # the rise into 40plus (the second request).
      expect(prompts.last).to include("[CONTEXT:")
    end

    it "adds what the turn appended since the server's last count to the line the model gets (a big tool result)" do
      prompts = []
      responses = [%(<|tool_call>call:execute{command: "head -c 40000 /dev/zero | tr '\\\\0' a"}<tool_call|>), "done"]
      allow(client).to receive(:complete) do |prompt, **kwargs|
        prompts << prompt
        kwargs[:on_chunk]&.call(content: "", payload: { "usage" => { "prompt_tokens" => 5_000, "completion_tokens" => 20 },
                                                        "n_ctx" => 20_000 })
        responses.shift
      end

      result = kernel.run([{ role: "user", content: "read it" }], max_tool_output_chars: 50_000)

      # 5,000 counted by the server + ~10,000 for the 40,000-character result.
      line = result.conversation.find { |m| m[:kind] == "context" }
      expect(line).not_to be_nil
      expect(line[:content]).to start_with("[CONTEXT: about 75% of the context window is in use (as the server reports; bucket=60plus).")
      expect(prompts[1]).to include(line[:content])
    end

    it "uses the configured window when the server reports usage but no n_ctx" do
      # llama.cpp's final /completion chunk carries token counts but no n_ctx.
      ENV.delete("SAMAGOTCHI_CONTEXT_WINDOW_TOKENS")
      Samagotchi::Config.reload!(cli_overrides: { "context.window_tokens" => 200_000 })
      allow(client).to receive(:context_window).and_return(nil)
      events = []
      responses = [%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done"]
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "", payload: { "stop" => true, "tokens_evaluated" => 120_000, "tokens_predicted" => 80 })
        responses.shift
      end

      kernel.run([{ role: "user", content: "check" }], on_stream_event: ->(e) { events << e })
      status = events.select { |e| e[:type] == :context_status }.map { |e| e[:status] }

      expect(status.last).to include("src=server", "window_tokens=200000", "window_src=cli", "est_pct=60.0")
    ensure
      Samagotchi::Config.reload!(cli_overrides: {})
    end

    it "sizes context against the window the server reports, over config" do
      Samagotchi::Config.reload!(cli_overrides: { "context.window_tokens" => 200_000 })
      allow(client).to receive(:context_window).with(model: "Gemma-4B-it").and_return(128_000)
      events = []
      responses = [%(<|tool_call>call:execute{command: "echo hi"}<tool_call|>), "done"]
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "", payload: { "stop" => true, "tokens_evaluated" => 64_000, "tokens_predicted" => 80 })
        responses.shift
      end

      kernel.run([{ role: "user", content: "check" }], on_stream_event: ->(e) { events << e })
      started = events.select { |e| e[:type] == :generation_started }
      status = events.select { |e| e[:type] == :context_status }

      expect(started.map { |e| e.slice(:context_window_tokens, :context_window_source) }.uniq)
        .to eq([{ context_window_tokens: 128_000, context_window_source: :server }])
      expect(status.last[:status]).to include("window_tokens=128000", "window_src=server", "est_pct=50.0")
      expect(status.last[:usage]).to include(window_tokens: 128_000, window_source: :server)
    ensure
      Samagotchi::Config.reload!(cli_overrides: {})
    end

    it "still falls back to the synthetic estimate when the server reports no usage" do
      prompts = []
      events = []
      allow(client).to receive(:complete) do |prompt, **kwargs|
        prompts << prompt
        kwargs[:on_chunk]&.call(content: "ok", payload: {})
        "ok"
      end
      stub_context_estimate(
        window_tokens: 256_000,
        estimated_used_tokens: 90_000,
        estimated_remaining_tokens: 166_000,
        estimated_pct: 35.2,
        source: "estimate"
      )

      result = kernel.run([{ role: "user", content: "hello" }], on_stream_event: ->(e) { events << e })
      status_events = events.select { |e| e[:type] == :context_status }

      expect(status_events.size).to eq(1)
      expect(status_events.first[:status]).to include("CONTEXT_STATUS")
      expect(status_events.first[:status]).to include("src=estimate")
      expect(status_events.first[:status]).to include("bucket=20plus")
      expect(prompts.first).not_to include("CONTEXT_STATUS")
      expect(result.context_status).to include(est_pct: 35.2, bucket: "20plus")
    end

    describe "context status settings" do
      before do
        ENV["SAMAGOTCHI_CONTEXT_WINDOW_TOKENS"] = "10000"
        allow(client).to receive(:context_window).and_return(nil)
      end

      def status_lines(conversation, responses)
        events = []
        allow(client).to receive(:complete) { responses.shift }
        kernel.run(conversation, on_stream_event: ->(e) { events << e })
        events.select { |e| e[:type] == :context_status }.map { |e| e[:status] }
      end

      it "estimates from context.chars_per_token when the server reports no counts" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        prompts = []
        events = []
        allow(client).to receive(:complete) do |prompt|
          prompts << prompt
          "ok"
        end

        result = kernel.run([{ role: "user", content: "x" * 2_500 }], on_stream_event: ->(e) { events << e })

        status = events.find { |e| e[:type] == :context_status }
        expect(status[:usage]).to include(window_tokens: 10_000, window_source: :env, source: "estimate",
                                          estimated_used_tokens: prompts.first.length,
                                          estimated_remaining_tokens: 10_000 - prompts.first.length)
        expect(status[:status]).to include("bucket=20plus", "thresholds=20,40,60,80", "src=estimate", "window_src=env")
        expect(result.context_status[:bucket]).to eq("20plus")
      end

      it "names buckets after context.status_thresholds (bad values dropped, sorted)" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"] = "70, 0, 30, abc, 30"

        lines = status_lines([{ role: "user", content: "x" * 4_000 }], ["ok"])

        expect(lines.size).to eq(1)
        expect(lines.first).to include("bucket=30plus", "thresholds=30,70", "context healthy")
        lines = status_lines([{ role: "user", content: "x" * 8_000 }], ["ok"])
        expect(lines.first).to include("bucket=70plus", "context critical")
      end

      it "leaves the model a line from the second configured threshold up, the top one's critical" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        ENV["SAMAGOTCHI_CONTEXT_STATUS_THRESHOLDS"] = "10,50"
        allow(client).to receive(:complete).and_return("ok")

        result = kernel.run([{ role: "user", content: "x" * 6_000 }])

        line = result.conversation.find { |m| m[:kind] == "context" }
        expect(line[:content]).to include("bucket=50plus", "context critical")
      end

      it "advises delegating only in a turn whose tools have delegate" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        allow(client).to receive(:complete).and_return("ok")

        lines = %w[full child].map do |name|
          tools = Samagotchi::Tools::Builtins.registry
          tools.toolkit = Samagotchi::Toolkit.new(name: name).resolve(Samagotchi::Toolkit.kits)
          bare = described_class.new(client: client, services: Samagotchi::ToolHost::Services.none(tools: tools))
          bare.run([{ role: "user", content: "x" * 8_500 }]).conversation.find { |m| m[:kind] == "context" }[:content]
        end

        expect(lines).to all(include("context critical"))
        expect(lines.map { |line| line.include?("delegate broad work") }).to eq([true, false])
      end

      it "streams an event on every request, but the model's own line only on a rise" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        responses = Array.new(3) { %(<|tool_call>call:execute{command: "echo hi"}<tool_call|>) } + ["done"]

        events = []
        allow(client).to receive(:complete) { responses.shift }
        result = kernel.run([{ role: "user", content: "x" * 4_000 }], on_stream_event: ->(e) { events << e })

        # Every request streams :context_status (four tool-loop iterations,
        # four events). The prompt lands in a guidance bucket (40plus): the
        # single rise into it on the first request leaves the model exactly one
        # of its own lines; the unchanged buckets after it leave none.
        status_events = events.select { |e| e[:type] == :context_status }
        expect(status_events.size).to eq(4)
        expect(result.conversation.count { |m| m[:kind] == "context" }).to eq(1)
      end

      it "resumes from a legacy session's CONTEXT_STATUS line: a stream but no model line for its bucket" do
        ENV["SAMAGOTCHI_CONTEXT_CHARS_PER_TOKEN"] = "1"
        legacy = { role: "system", content: "CONTEXT_STATUS window_tokens=10000 est_pct=25.0 bucket=20plus" }

        events = []
        allow(client).to receive(:complete).and_return("ok")
        result = kernel.run([{ role: "user", content: "x" * 2_500 }, legacy, { role: "user", content: "more" }],
                            on_stream_event: ->(e) { events << e })

        # The estimate streams on every request (so the chip is never
        # missing), but the resumed bucket is not a rise: no [CONTEXT: line
        # for the model.
        expect(events.any? { |e| e[:type] == :context_status }).to be(true)
        expect(result.conversation.none? { |m| m[:kind] == "context" }).to be(true)
      end
    end

    it "emits bucket-aware actionable guidance" do
      expect(Samagotchi::ContextStatus.guidance("20plus")).to include("proceed normally")
      expect(Samagotchi::ContextStatus.guidance("40plus")).to include("prefer targeted")
      expect(Samagotchi::ContextStatus.guidance("60plus")).to include("concise")
      expect(Samagotchi::ContextStatus.guidance("80plus")).to include("handoff note")
      expect(Samagotchi::ContextStatus.guidance("under20")).to include("proceed normally")
    end

    it "fits the guidance to custom thresholds: the top bucket critical, the first healthy" do
      six = [10, 20, 30, 50, 70, 90]
      expect(%w[under10 10plus 20plus 30plus 50plus 70plus 90plus].map { |b| Samagotchi::ContextStatus.guidance(b, six)[/\Acontext (\w+)/, 1] })
        .to eq(%w[healthy healthy healthy healthy moderate elevated critical])
      expect(%w[30plus 60plus 90plus].map { |b| Samagotchi::ContextStatus.guidance(b, [30, 60, 90])[/\Acontext (\w+)/, 1] })
        .to eq(%w[healthy elevated critical])
    end

    it "dispatches a canonical read call with the correct path" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:read{path: "Gemfile"}<tool_call|>) : "ok"
      end
      kernel.run([{ role: "user", content: "read gemfile" }])
      expect(prompts[1]).to include("response:read{value:")
    end

    it "dispatches a canonical read call with line-range params" do
      responses = [
        %(<|tool_call>call:read{path: "Gemfile", start_line: 1, end_line: 1}<tool_call|>),
        "ok"
      ]
      allow(client).to receive(:complete).and_return(*responses)

      result = kernel.run([{ role: "user", content: "read first line" }])
      event = result.tool_activity.find { |entry| entry[:tool] == "read" }

      expect(result.output).to eq("ok")
      expect(event[:params]).to include("lines=1-1")
    end

    it "dispatches a canonical write call with path and content params" do
      # Its own folder: other suites (worktrees, parallel runs) write too.
      dir = Dir.mktmpdir("native-write")
      path = File.join(dir, "native_write_test.txt")
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        if prompts.length == 1
          %(<|tool_call>call:write{path: "#{path}", content: "hello native"}<tool_call|>)
        else
          "written"
        end
      end
      result = kernel.run([{ role: "user", content: "write" }])
      expect(result.output).to eq("written")
      expect(prompts[1]).to include("response:write{value:")
      expect(File.read(path)).to eq("hello native")
    ensure
      FileUtils.rm_rf(dir) if dir
    end

    it "preserves raw thoughts between same-turn tool calls" do
      model_output = %(<|think|>plan first\n<|tool_call>call:execute{command: "echo one"}<tool_call|>)
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? model_output : "finished"
      end
      result = kernel.run([{ role: "user", content: "list files" }])
      expect(result.output).to eq("finished")
      expect(prompts[1]).to include("<|think|>plan first")
    end

    it "returns empty text when the final response is only a thought block" do
      model_output = %(<|think|>internal reasoning\nstill thought)
      allow(client).to receive(:complete).and_return(model_output)
      expect(kernel.run([{ role: "user", content: "answer" }]).output).to eq("")
    end

    it "strips emitted thought-channel output from the final response" do
      model_output = %(<|channel>thought
The user said "hello". I should respond briefly.
<channel|>Hello!)
      allow(client).to receive(:complete).and_return(model_output)
      expect(kernel.run([{ role: "user", content: "hello" }]).output).to eq("Hello!")
    end

    it "preserves tool dispatch when a thought-channel block precedes a tool call" do
      model_output = %(<|channel>thought
Need to inspect the filesystem first.
<channel|><|tool_call>call:execute{command: "echo after-channel"}<tool_call|>)
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? model_output : "finished"
      end
      result = kernel.run([{ role: "user", content: "run" }])
      expect(result.output).to eq("finished")
      expect(prompts[1]).to include("stdout:\nafter-channel")
    end

    it "strips previous model thoughts from history before the next standard turn" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        "ok"
      end

      history = [
        { role: "user", content: "first" },
        { role: "model", content: "Answer<|think|>private chain of thought" },
        { role: "user", content: "second" }
      ]
      kernel.run(history)
      expect(prompts.first).not_to include("private chain of thought")
      expect(prompts.first).to include("Answer")
    end

    it "strips previous thought-channel output from history before the next standard turn" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        "ok"
      end

      history = [
        { role: "user", content: "first" },
        { role: "model", content: %(<|channel>thought\nprivate reasoning\n<channel|>Answer) },
        { role: "user", content: "second" }
      ]
      kernel.run(history)
      expect(prompts.first).not_to include("private reasoning")
      expect(prompts.first).to include("Answer")
    end

    # A step-limit Continue resumes the run before it (reasoning_since:, the
    # Engine's resume_from): that run's thought blocks stay in the prompt,
    # as they do within one run, so it starts with what the server has
    # cached. A steer the run merged left its earlier thoughts in the
    # prompt (nothing re-sanitizes within a run): they stay too. Only a user
    # entry added after the run's last reply (a !cmd's output) strips the
    # thoughts before it (ReasoningHistory.run_start has the rule's cases).
    describe "a resumed run (reasoning_since:)" do
      let(:call_one) { %(<|think|>plan first\n<|tool_call>call:execute{command: "echo one"}<tool_call|>) }
      let(:exhausted_run) do
        [{ role: "user", content: "go" }, { role: "model", content: call_one },
         { role: "tool_response", content: "stdout:\none\n\nexit: 0" }]
      end

      def first_prompt(history, **options)
        prompts = []
        allow(client).to receive(:complete) do |prompt|
          prompts << prompt
          "ok"
        end
        kernel.run(history, **options)
        prompts.first
      end

      it "keeps the earlier run's thought blocks from the index on" do
        expect(first_prompt(exhausted_run, reasoning_since: 1)).to include("<|think|>plan first")
      end

      it "strips them all without it, as before (nil)" do
        prompt = first_prompt(exhausted_run, reasoning_since: nil)

        expect(prompt).not_to include("plan first")
        expect(prompt).to include("echo one")
      end

      it "keeps a thought before a steer the resumed run merged (ReasoningHistory.run_start)" do
        later = %(<|think|>after the steer\n<|tool_call>call:execute{command: "echo two"}<tool_call|>)
        history = exhausted_run + [{ role: "user", content: "finish and commit" }, { role: "model", content: later },
                                   { role: "tool_response", content: "stdout:\ntwo\n\nexit: 0" }]

        prompt = first_prompt(history, reasoning_since: 1)

        expect(prompt).to include("<|think|>plan first", "<|think|>after the steer")
      end

      it "strips the thoughts before a user entry added after the run's last reply (a !cmd's output)" do
        prompt = first_prompt(exhausted_run + [{ role: "user", content: "!ls output" }], reasoning_since: 1)

        expect(prompt).not_to include("plan first")
        expect(prompt).to include("echo one")
      end
    end

    it "stops after max_iterations to prevent runaway loops" do
      call_count = 0
      allow(client).to receive(:complete) do
        call_count += 1
        %(<|tool_call>call:execute{command: "echo loop"}<tool_call|>)
      end
      kernel.run([{ role: "user", content: "loop" }], max_iterations: 3)
      expect(call_count).to eq(3)
    end

    it "returns a resumable result when max_iterations is reached with tool calls pending" do
      allow(client).to receive(:complete)
        .and_return(%(<|tool_call>call:execute{command: "echo loop"}<tool_call|>))

      result = kernel.run([{ role: "user", content: "loop" }], max_iterations: 1)

      expect(result).to be_exhausted
      expect(result).to have_attributes(pending_tool_calls?: true, resumable?: true)
      expect(result.conversation.last[:role]).to eq("tool_response")
      expect(result.conversation.last[:content]).to include("[execute]")
    end

    it "leaves the tool-call markup out of an exhausted result's output" do
      allow(client).to receive(:complete)
        .and_return(%(Checking the loop.\n<|tool_call>call:execute{command: "echo loop"}<tool_call|>))

      result = kernel.run([{ role: "user", content: "loop" }], max_iterations: 1)

      expect(result).to be_exhausted
      expect(result.output).to eq("Checking the loop.")
      expect(result.conversation.find { |m| m[:role] == "model" }[:content]).to include("<|tool_call>")
    end

    it "can resume from a previous exhausted result's conversation" do
      prompts = []
      responses = [
        %(<|tool_call>call:execute{command: "echo resumed"}<tool_call|>),
        "finished"
      ]

      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        responses.shift
      end

      partial = kernel.run([{ role: "user", content: "resume" }], max_iterations: 1)
      result = kernel.run(partial.conversation, max_iterations: 2)

      expect(partial).to be_resumable
      expect(result.output).to eq("finished")
      expect(result).not_to be_resumable
      expect(prompts[1]).to include("response:execute{value:")
      expect(prompts[1]).to include("stdout:\nresumed")
    end

    it "returns an error message for unknown canonical tools" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:unknown_tool{command: "hi"}<tool_call|>) : "OK"
      end
      kernel.run([{ role: "user", content: "test" }])
      # The error tells the model what to do; it never repeats the wrong name
      # (the prompt keeps the model's own call, so assert on the error text).
      expect(prompts[1]).to include("Error: no such tool")
    end

    it "restores escaped literal control tokens in final user-visible output" do
      allow(client).to receive(:complete).and_return("literal [[SAMAGOTCHI_LITERAL_TURN_END]] token")

      expect(kernel.run([{ role: "user", content: "answer" }]).output).to eq("literal <turn|> token")
    end

    it "restores escaped literal control tokens in tool call params before dispatch" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "literal_tokens.txt")
        responses = [
          %(<|tool_call>call:write{path: "#{path}", content: "before [[SAMAGOTCHI_LITERAL_TURN_END]] after"}<tool_call|>),
          "done"
        ]
        allow(client).to receive(:complete).and_return(*responses)

        result = kernel.run([{ role: "user", content: "write literal token" }])

        expect(result.output).to eq("done")
        expect(File.read(path)).to eq("before <turn|> after")
      end
    end

    it "forwards generation stream events when a callback is provided" do
      events = []

      allow(client).to receive(:complete) do |_prompt, **kwargs|
        on_chunk = kwargs[:on_chunk]
        on_chunk&.call(content: "Hel", payload: { "content" => "Hel" })
        on_chunk&.call(content: "lo", payload: { "content" => "lo" })
        "Hello"
      end

      result = kernel.run(
        [{ role: "user", content: "hi" }],
        on_stream_event: ->(event) { events << event }
      )

      expect(result.output).to eq("Hello")
      expect(events.map { |event| event[:type] }).to include(:generation_started, :generation_chunk, :generation_completed)
      expect(events.count { |event| event[:type] == :generation_chunk }).to eq(2)
      expect(events.select { |event| event[:type] == :generation_chunk }.map { |event| event[:content] }).to eq(%w[Hel lo])
    end

    # llama.cpp's last /completion chunk carries the whole rendered prompt:
    # nothing reads it (the kernel takes usage, cache counts and the model
    # from the payload before the event), and every SSE client would get it.
    it "keeps the echoed prompt out of :generation_chunk, leaving the rest of the payload" do
      events = []
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "Hi", payload: { "content" => "Hi" })
        kwargs[:on_chunk]&.call(content: "", payload: { "content" => "", "stop" => true, "tokens_evaluated" => 11_892,
                                                        "prompt" => "the whole rendered prompt",
                                                        "timings" => { "prompt_n" => 522 } })
        "Hi"
      end

      kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event })

      last = events.select { |event| event[:type] == :generation_chunk }.last
      expect(last[:payload]).to eq("content" => "", "stop" => true, "tokens_evaluated" => 11_892,
                                   "timings" => { "prompt_n" => 522 })
      completed = events.find { |event| event[:type] == :generation_completed }
      expect(completed).to include(prompt_tokens: 11_892)
    end

    it "names the model the server reports in :generation_completed, next to the one asked for" do
      events = []
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "Hi", payload: { "content" => "Hi" })
        kwargs[:on_chunk]&.call(content: "", payload: { "content" => "", "stop" => true, "model" => "ornith-1.5" })
        "Hi"
      end

      kernel.run([{ role: "user", content: "hi" }], model_name: "qwen-asked", on_stream_event: ->(event) { events << event })

      completed = events.find { |event| event[:type] == :generation_completed }
      expect(completed).to include(served_model: "ornith-1.5", requested_model: "qwen-asked")
    end

    it "puts the generation's prompt-cache counts on :generation_completed (llama.cpp: cache_n of tokens_evaluated)" do
      events = []
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "Hi", payload: { "content" => "Hi" })
        kwargs[:on_chunk]&.call(content: "", payload: { "content" => "", "stop" => true, "tokens_evaluated" => 11_892,
                                                        "tokens_predicted" => 3,
                                                        "timings" => { "cache_n" => 11_370, "prompt_n" => 522 } })
        "Hi"
      end

      kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event })

      completed = events.find { |event| event[:type] == :generation_completed }
      expect(completed).to include(prompt_tokens: 11_892, cached_tokens: 11_370, cache_write_tokens: nil)
    end

    it "puts what the server prefilled again of the last request's prompt on :generation_completed, from the second request" do
      meter = Samagotchi::ReprefillMeter.new
      kernel = described_class.new(client: client, reprefill: meter)
      events = []
      counts = [[1_000, 900], [1_500, 600], [1_600, 1_500], [1_700, 1_590], [1_800, 0]]
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        prompt, cached = counts.shift
        kwargs[:on_chunk]&.call(content: "Hi", payload: { "content" => "Hi", "stop" => true, "tokens_evaluated" => prompt,
                                                          "tokens_predicted" => 1, "timings" => { "cache_n" => cached } })
        "Hi"
      end

      5.times { kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event }) }

      # Under 128 tokens (a cache block's rounding) is none: never a 0.
      completed = events.select { |event| event[:type] == :generation_completed }
      expect(completed.map { |event| event[:reprefill_tokens] }).to eq([nil, 400, nil, nil, nil])
      model = completed.last[:requested_model]
      # The warm-up's prompt counts nothing; its start (warmed_up!) starts the meter over.
      kernel.warmup_prompt([{ role: "user", content: "hi" }])
      expect(meter.tokens(model, client: client, prompt: 1_900, cached: 100)).to eq(1_700)
      kernel.warmed_up!
      expect(meter.tokens(model, client: client, prompt: 1_800, cached: 100)).to be_nil
      expect(meter.tokens("other", client: client, prompt: 1_800, cached: 100)).to be_nil
    end

    # Two hosts can serve the same bare model id: a host switch (the Engine
    # points the kernel at the new host's client) is a model switch too, whose
    # prefill SessionMetrics counts as the switch's, never as a re-prefill.
    it "starts the re-prefill count over when the kernel's client (the host) changes, the bare model the same" do
      events = []
      counts = [[5_000, 4_000], [5_200, 1_000], [5_400, 1_000], [5_600, 1_000]]
      complete = lambda do |_prompt, **kwargs|
        prompt, cached = counts.shift
        kwargs[:on_chunk]&.call(content: "Hi", payload: { "content" => "Hi", "stop" => true, "tokens_evaluated" => prompt,
                                                          "tokens_predicted" => 1, "timings" => { "cache_n" => cached } })
        "Hi"
      end
      other = instance_double(Samagotchi::Client)
      [client, other].each { |host| allow(host).to receive(:complete, &complete) }
      run = -> { kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event }) }

      2.times { run.call }
      kernel.tool_host.client = other
      2.times { run.call }

      expect(events.select { |event| event[:type] == :generation_completed }.map { |event| event[:reprefill_tokens] })
        .to eq([nil, 4_000, nil, 4_400])
    end

    it "counts the generation's thinking in :generation_completed (Gemma: its thought blocks)" do
      events = []
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        kwargs[:on_chunk]&.call(content: "<|think|>hmm, well", payload: {})
        kwargs[:on_chunk]&.call(content: "<|channel>Hi", payload: {})
        "<|think|>hmm, well<|channel>Hi"
      end

      kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event })

      completed = events.find { |event| event[:type] == :generation_completed }
      expect(completed).to include(content_length: 30, thinking_chars: 18)
    end

    describe "the chunk lanes (text: and thinking: on every native chunk)" do
      def stream_chunks(kernel, *responses)
        events = []
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          pieces = responses.shift
          pieces.each { |piece| kwargs[:on_chunk]&.call(content: piece, payload: {}) }
          pieces.join
        end
        result = kernel.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event })
        [result, events]
      end

      def lanes(events, iteration)
        chunks = events.select { |e| e[:type] == :generation_chunk && e[:iteration] == iteration }
        expect(chunks).to all(include(:text, :thinking))
        { text: chunks.map { |e| e[:text] }.join, thinking: chunks.map { |e| e[:thinking] }.join }
      end

      it "splits a Gemma stream: the thought channel to thinking, the answer to text, raw content kept" do
        pieces = ["<|channel>thought\nweighing ", "options<channel|>", "Hello ", "from ", "Gemma."]
        _result, events = stream_chunks(kernel, pieces)

        expect(lanes(events, 1)).to eq(text: "Hello from Gemma.", thinking: "\nweighing options")
        expect(events.select { |e| e[:type] == :generation_chunk }.map { |e| e[:content] }).to eq(pieces)
        expect(events.find { |e| e[:type] == :generation_completed }).to include(thinking_chars: "\nweighing options".length)
      end

      it "gives a Gemma chunk with nothing visible an empty text (a tool call body is dropped)" do
        allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
        _result, events = stream_chunks(kernel, ['<|tool_call>call:memory_read{name:<|"|>notes<|"|>}', "<tool_call|>"], ["Done."])

        expect(lanes(events, 1)).to eq(text: "", thinking: "")
        expect(lanes(events, 2)).to eq(text: "Done.", thinking: "")
      end

      it "keeps Qwen's lanes as they were" do
        qwen = described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36)
        _result, events = stream_chunks(qwen, ["<think>", "reason", "</think>", "hi ", "<tool_", "call>x</tool_call>", "there"])

        expect(lanes(events, 1)).to eq(text: "hi there", thinking: "reason")
      end

      it "starts each generation with a fresh splitter: one that ended inside a thought doesn't swallow the next" do
        original = ENV.fetch("SAMAGOTCHI_RETRY_EMPTY_ANSWER", nil)
        ENV["SAMAGOTCHI_RETRY_EMPTY_ANSWER"] = "1"
        qwen = described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36)
        result, events = stream_chunks(qwen, ["<think>", "never closed"], ["PONG"])

        expect(events.map { |e| e[:type] }).to include(:empty_answer_retry)
        expect(lanes(events, 2)).to eq(text: "PONG", thinking: "")
        completed = events.select { |e| e[:type] == :generation_completed }
        expect(completed.last[:thinking_chars]).to eq(0)
        expect(result.output).to eq("PONG")
      ensure
        original.nil? ? ENV.delete("SAMAGOTCHI_RETRY_EMPTY_ANSWER") : ENV["SAMAGOTCHI_RETRY_EMPTY_ANSWER"] = original
      end
    end

    it "counts the thinking a Qwen stream split off, and zero without any" do
      events = []
      responses = ["<think>\nlooping on a thought</think>\n\nok", "plain"]
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        response = responses.shift
        kwargs[:on_chunk]&.call(content: response, payload: {})
        response
      end
      qwen = described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36)

      2.times { qwen.run([{ role: "user", content: "hi" }], on_stream_event: ->(event) { events << event }) }

      counts = events.select { |event| event[:type] == :generation_completed }.map { |event| event[:thinking_chars] }
      expect(counts).to eq(["\nlooping on a thought".length, 0])
    end

    it "returns a canceled result when client generation is cancelled" do
      allow(client).to receive(:complete).and_raise(Samagotchi::Client::RequestCancelled.new(:manual))

      result = kernel.run([{ role: "user", content: "hi" }])

      expect(result).to be_canceled
      expect(result.cancellation_reason).to eq(:manual)
      expect(result.output).to eq("")
      expect(result.conversation).to eq([{ role: "user", content: "hi" }])
      expect(result).not_to be_resumable
    end

    it "emits generation_cancelled stream event on cancellation" do
      events = []
      allow(client).to receive(:complete).and_raise(Samagotchi::Client::RequestCancelled.new(:ctrl_c))

      kernel.run(
        [{ role: "user", content: "hi" }],
        on_stream_event: ->(event) { events << event }
      )

      expect(events.map { |event| event[:type] }).to include(:generation_started, :generation_cancelled)
      cancelled = events.find { |event| event[:type] == :generation_cancelled }
      expect(cancelled[:reason]).to eq(:ctrl_c)
    end

    it "emits generation_retrying stream events from client retry callbacks" do
      events = []
      retry_client = Class.new do
        def complete(_prompt, on_retry: nil, **_kwargs)
          on_retry&.call(
            attempt: 1,
            max_retries: 5,
            next_delay: 0.5,
            error_class: "Errno::ECONNREFUSED",
            error_message: "Connection refused"
          )
          "ok"
        end
      end.new
      retry_kernel = described_class.new(client: retry_client)

      retry_kernel.run(
        [{ role: "user", content: "hi" }],
        on_stream_event: ->(event) { events << event }
      )

      retrying = events.find { |event| event[:type] == :generation_retrying }
      expect(retrying).not_to be_nil
      expect(retrying[:attempt]).to eq(1)
      expect(retrying[:max_retries]).to eq(5)
      expect(retrying[:next_delay]).to eq(0.5)
      expect(retrying[:error_class]).to eq("Errno::ECONNREFUSED")
    end

    it "emits tool_call_started events with tool call details" do
      events = []
      responses = [
        %(<|tool_call>call:read{path: "memories/refactoring_backlog.md"}<tool_call|>),
        "done"
      ]

      allow(client).to receive(:complete).and_return(*responses)

      kernel.run(
        [{ role: "user", content: "read memory file" }],
        on_stream_event: ->(event) { events << event }
      )

      tool_event = events.find { |event| event[:type] == :tool_call_started }
      expect(tool_event).not_to be_nil
      expect(tool_event).to include(tool: "read", call_index: 1, call_count: 1)
      expect(tool_event[:call]).to include(name: "read", content: "memories/refactoring_backlog.md")
      expect(tool_event[:params]).to eq('path="memories/refactoring_backlog.md"')
    end

    it "emits tool_call_completed events with activity details" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "big.md")
        File.write(path, "x" * (Samagotchi::ToolOutputCut::DEFAULT_MAX_CHARS + 100))
        events = []
        responses = [
          %(<|tool_call>call:read{path: "#{path}"}<tool_call|>),
          "done"
        ]

        allow(client).to receive(:complete).and_return(*responses)

        kernel.run(
          [{ role: "user", content: "read the file" }],
          on_stream_event: ->(event) { events << event }
        )

        tool_event = events.find { |event| event[:type] == :tool_call_completed }
        expect(tool_event).not_to be_nil
        expect(tool_event).to include(tool: "read", call_index: 1, call_count: 1)
        # The file exceeds the default cap, so the emitted output is capped and
        # flagged as truncated; the activity summary is unaffected.
        expect(tool_event[:output]).to start_with("[read]\n")
        expect(tool_event[:output].length).to be <= Samagotchi::ToolOutputCut::DEFAULT_MAX_CHARS
        expect(tool_event[:output_truncated]).to be(true)
        # The params are cut past a length, and a temp dir's path is as long as
        # the machine's $TMPDIR makes it: only their start is fixed.
        expect(tool_event[:activity]).to include(
          action: "reading file",
          tool: "read",
          params: start_with(%(path="#{path[0, 20]})),
          status: "ok"
        )
      end
    end

    describe ":tool_call_completed output and output_truncated" do
      it "includes the dispatched output and flags output_truncated: false when within cap" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "small.txt")
          File.write(path, "hello world")
          events = []
          allow(client).to receive(:complete).and_return(
            %(<|tool_call>call:read{path: "#{path}"}<tool_call|>),
            "done"
          )
          kernel.run(
            [{ role: "user", content: "read" }],
            on_stream_event: ->(event) { events << event }
          )

          completed = events.find { |event| event[:type] == :tool_call_completed }
          expect(completed[:output]).to eq("[read]\nhello world")
          expect(completed[:output_truncated]).to be(false)
        end
      end

      it "truncates output to the cap and flags output_truncated: true" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "big.txt")
          File.write(path, "x" * 5000)
          events = []
          allow(client).to receive(:complete).and_return(
            %(<|tool_call>call:read{path: "#{path}"}<tool_call|>),
            "done"
          )
          kernel.run(
            [{ role: "user", content: "read" }],
            max_tool_output_chars: 1000,
            on_stream_event: ->(event) { events << event }
          )

          completed = events.find { |event| event[:type] == :tool_call_completed }
          expect(completed[:output].length).to be <= 1000
          expect(completed[:output]).to start_with("[read]\nxxx")
          expect(completed[:output]).to match(/\n\[cut: \d+ of \d+ chars; read it in parts\]\z/)
          expect(completed[:output_truncated]).to be(true)
        end
      end

      it "honors SAMAGOTCHI_MAX_TOOL_OUTPUT_CHARS for the default cap" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "big.txt")
          File.write(path, "z" * 5000)
          original = ENV["SAMAGOTCHI_MAX_TOOL_OUTPUT_CHARS"]
          ENV["SAMAGOTCHI_MAX_TOOL_OUTPUT_CHARS"] = "42"
          events = []
          allow(client).to receive(:complete).and_return(
            %(<|tool_call>call:read{path: "#{path}"}<tool_call|>),
            "done"
          )
          kernel.run([{ role: "user", content: "read" }], on_stream_event: ->(event) { events << event })

          completed = events.find { |event| event[:type] == :tool_call_completed }
          expect(completed[:output]).to match(/\A\[read\]\n.{35}\n\[cut: 42 of \d+ chars; read it in parts\]\z/)
          expect(completed[:output_truncated]).to be(true)
        ensure
          original.nil? ? ENV.delete("SAMAGOTCHI_MAX_TOOL_OUTPUT_CHARS") : ENV["SAMAGOTCHI_MAX_TOOL_OUTPUT_CHARS"] = original
        end
      end

      it "carries the unknown-tool error string and error status" do
        events = []
        allow(client).to receive(:complete).and_return(
          %(<|tool_call>call:frobnicate{bogus: 1}<tool_call|>),
          "done"
        )
        kernel.run([{ role: "user", content: "call a missing tool" }], on_stream_event: ->(event) { events << event })

        completed = events.find { |event| event[:type] == :tool_call_completed }
        expect(completed[:output].to_s).to start_with("Error: no such tool. Available:")
        expect(completed[:output].to_s).not_to match(/\bfrobnicate\b/i)
        expect(completed[:activity][:status]).to eq("error")
      end

      it "runs an execute-shaped call for a shell-like name as execute" do
        # `Bash` (capital) can't ride this profile's parser (its call names
        # are lowercase), so the case-insensitive branch is covered in
        # registry_spec; here the full run with a lowercase shell name.
        responses = [%(<|tool_call>call:bash{command: "pwd"}<tool_call|>), "done"]
        allow(client).to receive(:complete) { responses.shift }
        events = []
        kernel.run([{ role: "user", content: "run a shell" }], on_stream_event: ->(event) { events << event })

        completed = events.find { |event| event[:type] == :tool_call_completed }
        expect(completed[:tool]).to eq("execute")
        expect(completed[:output]).to start_with("[execute]")
        expect(completed[:output]).to include(Dir.pwd)
        expect(completed[:activity]).to include(tool: "execute", called_as: "bash", status: "ok")
      end

      it "keeps a shell-like name that isn't execute-shaped unknown, and points it at execute" do
        # {command: 5} is not a String main argument: the alias doesn't take
        # and the old unknown-tool error (shell-like, execute offered) still applies.
        responses = [%(<|tool_call>call:bash{bogus: 1}<tool_call|>), "done"]
        allow(client).to receive(:complete) { responses.shift }
        events = []
        kernel.run([{ role: "user", content: "run a shell" }], on_stream_event: ->(event) { events << event })

        completed = events.find { |event| event[:type] == :tool_call_completed }
        expect(completed[:output]).to eq("Error: no such tool. Shell commands run with `execute` (same arguments).")
        expect(completed[:output]).not_to match(/\bbash\b/i)
        expect(completed[:activity][:status]).to eq("error")
      end

      it "lists the available tools for a shell-like name when execute is not offered" do
        registry = Samagotchi::Tools::Builtins.default.entries.reject { |entry| entry.name == "execute" }
        tools = Samagotchi::Tools::Registry.new.tap do |r|
          registry.each do |entry|
            r.register(entry.name, schema: entry.schema, handler: entry.handler, label: entry.label,
                                        preview: entry.preview, targets: entry.targets, source: entry.source,
                                        layer: entry.layer)
          end
        end
        attach_services(kernel.tool_host, tools: tools)

        events = []
        allow(client).to receive(:complete).and_return(
          %(<|tool_call>call:shell{command: "ls"}<tool_call|>),
          "done"
        )
        kernel.run([{ role: "user", content: "run a shell" }], on_stream_event: ->(event) { events << event })

        completed = events.find { |event| event[:type] == :tool_call_completed }
        expect(completed[:output]).to start_with("Error: no such tool. Available:")
        expect(completed[:output]).not_to include("shell")
        expect(completed[:output]).not_to include("execute")
      end

      it "carries the raised tool's error string and error status" do
        allow(Samagotchi::Tools::Read).to receive(:call).and_raise(RuntimeError.new("boom"))
        events = []
        allow(client).to receive(:complete).and_return(
          %(<|tool_call>call:read{path: "x"}<tool_call|>),
          "done"
        )
        kernel.run([{ role: "user", content: "read" }], on_stream_event: ->(event) { events << event })

        completed = events.find { |event| event[:type] == :tool_call_completed }
        expect(completed[:output].to_s).to eq("[read] Error: boom")
        expect(completed[:activity][:status]).to eq("error")
      end

      it "carries its own matching output per call across multiple calls in one iteration" do
        Dir.mktmpdir do |dir|
          a = File.join(dir, "a.txt"); File.write(a, "AAAA")
          b = File.join(dir, "b.txt"); File.write(b, "BBBB")
          events = []
          allow(client).to receive(:complete).and_return(
            %(<|tool_call>call:read{path: "#{a}"}<tool_call|>
<|tool_call>call:read{path: "#{b}"}<tool_call|>),
            "done"
          )
          kernel.run([{ role: "user", content: "read both" }], on_stream_event: ->(event) { events << event })

          completed = events.select { |event| event[:type] == :tool_call_completed }
          expect(completed.length).to eq(2)
          outputs = completed.map { |event| event[:output] }
          expect(outputs).to include("[read]\nAAAA")
          expect(outputs).to include("[read]\nBBBB")
          completed.each { |event| expect(event[:output_truncated]).to be(false) }
        end
      end

      it "caps the conversation tool_response content as it caps the event" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "big.txt")
          long = "y" * 5000
          File.write(path, long)
          allow(client).to receive(:complete).and_return(
            %(<|tool_call>call:read{path: "#{path}"}<tool_call|>),
            "done"
          )
          result = kernel.run([{ role: "user", content: "read" }], max_tool_output_chars: 1000)

          expect(result.output).to eq("done")
          tool_response = result.conversation.find { |message| message[:role] == "tool_response" }
          expect(tool_response[:content].length).to be <= 1000
          expect(tool_response[:content]).to match(/\A\[read\]\ny+\n\[cut: \d+ of \d+ chars; read it in parts\]\z/)
        end
      end
    end

    it "strips the 'command:' prefix when the value is unquoted" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? "<|tool_call>call:execute{command:echo hello}<tool_call|>" : "done"
      end
      kernel.run([{ role: "user", content: "run" }])
      expect(prompts[1]).to include("stdout:\nhello")
    end

    it "strips the 'path:' prefix when the value is unquoted (read)" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? "<|tool_call>call:read{path:Gemfile}<tool_call|>" : "ok"
      end
      kernel.run([{ role: "user", content: "read gemfile" }])
      expect(prompts[1]).to include("response:read{value:")
    end

    # ── Gemma 4 <|"|> string delimiter ────────────────────────────────────────
    # Gemma 4 uses <|"|> as a delimiter for string values.  The harness must
    # not treat the <| part as a control-token boundary and must strip the
    # delimiter tokens so clean values reach the tools.

    it "parses a canonical execute call with Gemma string delimiters around the value" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:execute{command:<|"|>echo hello<|"|>}<tool_call|>) : "done"
      end
      kernel.run([{ role: "user", content: "run" }])
      expect(prompts[1]).to include("stdout:\nhello")
    end

    it "parses a canonical read call with Gemma string delimiters" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:read{path:<|"|>Gemfile<|"|>}<tool_call|>) : "ok"
      end
      kernel.run([{ role: "user", content: "read gemfile" }])
      expect(prompts[1]).to include("response:read{value:")
    end

    it "does not cut canonical tool call body at the <| inside a Gemma string delimiter" do
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? %(<|tool_call>call:execute{command:<|"|>echo boundary<|"|>}<tool_call|>) : "done"
      end
      kernel.run([{ role: "user", content: "run" }])
      expect(prompts[1]).to include("stdout:\nboundary")
    end

    it "does not cut canonical thought block at a <| inside a Gemma string delimiter" do
      model_output = %(<|think|>use <|"|>value<|"|> form\n<|tool_call>call:execute{command: "echo after-thought"}<tool_call|>)
      prompts = []
      allow(client).to receive(:complete) do |prompt|
        prompts << prompt
        prompts.length == 1 ? model_output : "done"
      end
      kernel.run([{ role: "user", content: "run" }])
      expect(prompts[1]).to include("stdout:\nafter-thought")
    end

    it "dispatches a canonical edit call with line-range params" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "range_edit.txt")
        File.write(path, "line 1\nline 2\nline 3\n")

        responses = [
          %(<|tool_call>call:edit{path: "#{path}", new_text: "line 2 updated\\n", start_line: 2, end_line: 2}<tool_call|>),
          "done"
        ]
        allow(client).to receive(:complete).and_return(*responses)

        result = kernel.run([{ role: "user", content: "range edit" }])
        event = result.tool_activity.find { |entry| entry[:tool] == "edit" }

        expect(result.output).to eq("done")
        expect(event[:params]).to include("lines=2-2")
        expect(File.read(path)).to eq("line 1\nline 2 updated\nline 3\n")
      end
    end

    it "dispatches a native task_create call and records task activity" do
      with_task_dir do
        responses = [
          %(<|tool_call>call:task_create{command: "ruby -e 'puts 12'"}<tool_call|>),
          "done"
        ]
        allow(client).to receive(:complete).and_return(*responses)

        result = kernel.run([{ role: "user", content: "run in background" }])
        event = result.tool_activity.find { |entry| entry[:tool] == "task_create" }

        expect(result.output).to eq("done")
        expect(event[:action]).to eq("starting background task")
        expect(event[:params]).to include("command=")
      end
    end

    it "parses native task_wait options" do
      call = kernel.parser.parse(
        '<|tool_call>call:task_wait{task_id: "task-1", timeout: 90, tail_lines: 5, done_pattern: "Done!"}<tool_call|>'
      ).first

      expect(call).to include(
        content: "task-1",
        timeout: "90",
        tail_lines: "5",
        done_pattern: "Done!"
      )
    end

    it "resolves memory_write name only (the `path` alias no longer satisfies the name slot)" do
      name_call = kernel.parser.parse('<|tool_call>call:memory_write{name: "secret_plan", scope: "project"}<tool_call|>').first
      expect(name_call[:path]).to eq("secret_plan")

      # A stray `path:` (the file-tool alias the model tends to emit) must NOT
      # satisfy the name slot; it resolves to nil so the guard can reject it.
      path_call = kernel.parser.parse('<|tool_call>call:memory_write{path: "secret_plan", scope: "project"}<tool_call|>').first
      expect(path_call[:path]).to be_nil
    end
  end

  describe "pending input injection" do
    let(:queue) { PendingInputQueue.new }

    it "injects a queued message as one merged user message before the next iteration" do
      responses = [
        %(<|tool_call>call:execute{command: "true"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete) do
        response = responses.shift
        # Simulate the user queueing a steering message while the model's
        # tool-call response is being dispatched, before the next iteration.
        queue.push("also check the specs") if responses.length == 1
        response
      end

      result = kernel.run(
        [{ role: "user", content: "run tests" }],
        pending_input: queue.method(:drain)
      )

      expect(result.output).to eq("done")
      injected = result.conversation.select { |m| m[:role] == "user" && m[:content].include?("also check the specs") }
      expect(injected.length).to eq(1)
    end

    it "merges multiple queued lines into a single user message" do
      queue.push("first note")
      queue.push("second note")
      allow(client).to receive(:complete).and_return("done")

      result = kernel.run(
        [{ role: "user", content: "hi" }],
        pending_input: queue.method(:drain)
      )

      merged = result.conversation.select { |m| m[:role] == "user" && m[:content].include?("first note") }
      expect(merged.length).to eq(1)
      expect(merged.first[:content]).to eq("first note\n\nsecond note")
      expect(queue).to be_empty
    end

    it "emits :pending_input_merged with iteration, count and content" do
      events = []
      allow(client).to receive(:complete).and_return("done")
      queue.push("steer me")

      kernel.run(
        [{ role: "user", content: "hi" }],
        pending_input: queue.method(:drain),
        on_stream_event: ->(event) { events << event }
      )

      merged = events.find { |event| event[:type] == :pending_input_merged }
      expect(merged).not_to be_nil
      expect(merged[:iteration]).to eq(1)
      expect(merged[:count]).to eq(1)
      expect(merged[:content]).to eq("steer me")
    end

    it "converts the no-tool-calls break into continue when input is queued" do
      # First generation returns plain text (would normally end the turn), but
      # a queued message must keep the turn alive for one more round.
      steering = PendingInputQueue.new
      responses = ["first answer", "second answer"]
      allow(client).to receive(:complete) do
        response = responses.shift
        # Steering arrives after the first plain-text answer, before the
        # no-tool-calls break decision is made.
        steering.push("follow-up question") if responses.length == 1
        response
      end

      events = []
      result = kernel.run(
        [{ role: "user", content: "hi" }],
        pending_input: steering.method(:drain),
        on_stream_event: ->(event) { events << event }
      )

      expect(result.output).to eq("second answer")
      expect(events.count { |event| event[:type] == :generation_started }).to eq(2)
      conversation = result.conversation
      follow_up = conversation.find_index { |m| m[:role] == "user" && m[:content] == "follow-up question" }
      final_model = conversation.rindex { |m| m[:role] == "model" }
      expect(follow_up).not_to be_nil
      expect(final_model).to be > follow_up
    end

    it "leaves input queued after a cancel instead of merging it into the dying turn" do
      controller = Samagotchi::CancellationController.new
      responses = [%(<|tool_call>call:execute{command: "true"}<tool_call|>)]
      allow(client).to receive(:complete) do
        raise Samagotchi::Client::RequestCancelled, controller.reason if controller.cancelled?

        # Ctrl-C while the tool runs, then a line sent before the turn ends.
        controller.cancel!(:ctrl_c)
        queue.push("sent after ctrl-c")
        responses.shift
      end
      events = []

      result = kernel.run([{ role: "user", content: "hi" }], pending_input: queue.method(:drain),
                                                            cancel_controller: controller,
                                                            on_stream_event: ->(event) { events << event })

      expect(result).to be_canceled
      expect(events.map { |event| event[:type] }).not_to include(:pending_input_merged)
      expect(queue.drain).to eq(["sent after ctrl-c"])
    end

    it "names the answer a merge follows on :pending_input_merged (none after tool results)" do
      steering = PendingInputQueue.new
      responses = [%(<|tool_call>call:execute{command: "true"}<tool_call|>), "first answer", "second answer"]
      allow(client).to receive(:complete) do
        response = responses.shift
        steering.push(responses.length == 1 ? "after the answer" : "after the tool") unless responses.empty?
        response
      end
      events = []

      kernel.run([{ role: "user", content: "hi" }], pending_input: steering.method(:drain),
                                                    on_stream_event: ->(event) { events << event })

      merges = events.select { |event| event[:type] == :pending_input_merged }
      expect(merges.map { |event| [event[:content], event[:answer]] })
        .to eq([["after the tool", nil], ["after the answer", "first answer"]])
    end

    it "starts a prompt-less (wake) turn with a delegate report: keys kept, read under the report's header" do
      prompts = []
      allow(client).to receive(:complete) { |prompt, **| prompts << prompt.to_s and "The child found 3." }
      report = Samagotchi::Steer::Line.new(text: "session: c1\nstatus: answered\n---\n3", source: "delegate_report",
                                           mark: { turn_start: true, turn_id: "T2" })
      drains = [[report]]

      result = kernel.run([{ role: "user", content: "hi" }, { role: "model", content: "started it" }],
                          pending_input: ->(at_answer: false) { drains.shift || [] })

      expect(result.conversation[2]).to eq(role: "user", kind: "input", source: "delegate_report", turn_start: true,
                                           turn_id: "T2", content: "session: c1\nstatus: answered\n---\n3", at: message_at)
      expect(prompts.first).to include("[Delegate report, delivered by chi when your delegate session ended its turn; ")
      expect(prompts.first).to include("its session:.]\nsession: c1\nstatus: answered")
    end

    describe "plugin steers (items from the Engine's drain)" do
      it "appends a steer as its own user message after the merged user line, mid-turn" do
        responses = [%(<|tool_call>call:execute{command: "true"}<tool_call|>), "done"]
        allow(client).to receive(:complete) { responses.shift }
        calls = []
        drain = lambda do |at_answer: false|
          calls << at_answer
          calls.length == 2 ? ["user line", { text: "how's it going?", source: "check-in" }] : []
        end
        events = []

        result = kernel.run([{ role: "user", content: "hi" }], pending_input: drain,
                                                              on_stream_event: ->(event) { events << event })

        tail = result.conversation.last(3)
        expect(tail[0]).to eq(role: "user", kind: "input", content: "user line", at: message_at)
        expect(tail[1]).to eq(role: "user", kind: "steer", source: "check-in", content: "how's it going?", at: message_at)
        expect(tail[2][:role]).to eq("model")
        merged = events.find { |event| event[:type] == :pending_input_merged }
        expect(merged).to include(count: 1, content: "user line", steers: [{ source: "check-in", text: "how's it going?" }])
      end

      it "a steer-only merge has count 0 and no content" do
        responses = [%(<|tool_call>call:execute{command: "true"}<tool_call|>), "done"]
        allow(client).to receive(:complete) { responses.shift }
        items = [[], [{ text: "nudge", source: "check-in" }]]
        events = []

        result = kernel.run([{ role: "user", content: "hi" }], pending_input: ->(at_answer: false) { items.shift || [] },
                                                              on_stream_event: ->(event) { events << event })

        expect(result.conversation.count { |m| m[:kind] == "steer" }).to eq(1)
        expect(events.find { |event| event[:type] == :pending_input_merged })
          .to include(count: 0, content: nil, steers: [{ source: "check-in", text: "nudge" }])
      end

      it "tells the drain which site it is: at_answer only after a final answer" do
        responses = [%(<|tool_call>call:execute{command: "true"}<tool_call|>), "done"]
        allow(client).to receive(:complete) { responses.shift }
        calls = []

        kernel.run([{ role: "user", content: "hi" }], pending_input: lambda { |at_answer: false|
          calls << at_answer
          []
        })

        expect(calls).to eq([false, false, true])
      end

      it "leaves the merge event without steers: for user lines only" do
        allow(client).to receive(:complete).and_return("done")
        queue.push("steer me")
        events = []

        kernel.run([{ role: "user", content: "hi" }], pending_input: queue.method(:drain),
                                                      on_stream_event: ->(event) { events << event })

        expect(events.find { |event| event[:type] == :pending_input_merged }).not_to have_key(:steers)
      end
    end

    it "survives a draining proc that raises" do
      allow(client).to receive(:complete).and_return("done")
      bad_drain = -> { raise "boom" }

      result = kernel.run(
        [{ role: "user", content: "hi" }],
        pending_input: bad_drain
      )
      expect(result.output).to eq("done")
    end

    it "orders injected input after tool_response and before the next model reply" do
      responses = [
        %(<|tool_call>call:execute{command: "true"}<tool_call|>),
        "done"
      ]
      allow(client).to receive(:complete) do
        response = responses.shift
        queue.push("steering") if responses.length == 1
        response
      end

      result = kernel.run(
        [{ role: "user", content: "hi" }],
        pending_input: queue.method(:drain)
      )

      roles = result.conversation.map { |m| m[:role] }
      tool_idx = roles.index("tool_response")
      user_idx = result.conversation.index { |m| m[:role] == "user" && m[:content] == "steering" }
      model_idx = roles.rindex("model")
      expect(tool_idx).not_to be_nil
      expect(user_idx).to eq(tool_idx + 1)
      expect(model_idx).to be > user_idx
    end
  end

  describe "cancel salvage" do
    it "appends the partial visible reply marked interrupted to the conversation" do
      allow(client).to receive(:complete) do |*_args, **kwargs|
        kwargs[:on_chunk]&.call(content: "Let me check the fi", payload: {})
        raise Samagotchi::Client::RequestCancelled, :ctrl_c
      end

      result = kernel.run([{ role: "user", content: "hi" }])

      expect(result).to be_canceled
      salvaged = result.conversation.find { |m| m[:role] == "model" && m[:interrupted] }
      expect(salvaged).not_to be_nil
      expect(salvaged[:content]).to include("Let me check the fi")
      expect(salvaged[:content]).to include("[interrupted]")
    end

    it "keeps the thinking streamed before a cancel on the salvaged partial" do
      allow(client).to receive(:complete) do |*_args, **kwargs|
        kwargs[:on_chunk]&.call(content: "<|channel>thought\nweighing it<channel|>Let me check ", payload: {})
        kwargs[:on_chunk]&.call(content: "the file", payload: {})
        raise Samagotchi::Client::RequestCancelled, :ctrl_c
      end

      result = kernel.run([{ role: "user", content: "hi" }])

      salvaged = result.conversation.find { |m| m[:interrupted] }
      expect(salvaged[:content]).to eq("Let me check the file\n[interrupted]")
      expect(salvaged[:thinking]).to eq("\nweighing it")
    end

    it "keeps only the cut generation's thinking, not an earlier step's" do
      calls = 0
      allow(client).to receive(:complete) do |*_args, **kwargs|
        calls += 1
        if calls == 1
          kwargs[:on_chunk]&.call(content: "<|channel>thought\nfirst step<channel|>", payload: {})
          next %(<|channel>thought\nfirst step<channel|><|tool_call>call:execute{command: "echo hi"}<tool_call|>)
        end
        kwargs[:on_chunk]&.call(content: "<|channel>thought\nsecond step<channel|>Now ", payload: {})
        raise Samagotchi::Client::RequestCancelled, :ctrl_c
      end

      result = kernel.run([{ role: "user", content: "hi" }])

      salvaged = result.conversation.find { |m| m[:interrupted] }
      expect(salvaged[:thinking]).to eq("\nsecond step")
    end

    it "drops an unterminated tool_call fragment from the salvaged partial" do
      allow(client).to receive(:complete) do |*_args, **kwargs|
        # Visible prose followed by an OPEN tool_call block that never closes:
        # the splitter must not route any of the fragment into the text lane.
        kwargs[:on_chunk]&.call(content: "checking now. <|tool_call>call:execute{command: \"rm", payload: {})
        raise Samagotchi::Client::RequestCancelled, :ctrl_c
      end

      result = kernel.run([{ role: "user", content: "hi" }])

      salvaged = result.conversation.find { |m| m[:interrupted] }
      expect(salvaged[:content]).to include("checking now.")
      expect(salvaged[:content]).not_to include("tool_call")
      expect(salvaged[:content]).not_to include("rm")
    end

    it "keeps completed tool calls and responses in the salvaged conversation" do
      call_count = 0
      allow(client).to receive(:complete) do |*_args, **kwargs|
        call_count += 1
        if call_count == 1
          %(<|tool_call>call:execute{command: "true"}<tool_call|>)
        else
          kwargs[:on_chunk]&.call(content: "partial", payload: {})
          raise Samagotchi::Client::RequestCancelled, :ctrl_c
        end
      end

      result = kernel.run([{ role: "user", content: "hi" }])

      roles = result.conversation.map { |m| m[:role] }
      expect(roles).to include("tool_response")
      expect(result.conversation.last[:interrupted]).to be(true)
    end

    it "returns an unsalvaged conversation when nothing visible streamed" do
      allow(client).to receive(:complete).and_raise(Samagotchi::Client::RequestCancelled.new(:manual))

      result = kernel.run([{ role: "user", content: "hi" }])

      expect(result.conversation).to eq([{ role: "user", content: "hi" }])
      expect(result.conversation.none? { |m| m[:interrupted] }).to be(true)
    end
  end

  describe "failed turn" do
    it "hands the conversation built so far back on the error" do
      call_count = 0
      allow(client).to receive(:complete) do |*_args, **kwargs|
        call_count += 1
        next %(<|tool_call>call:execute{command: "true"}<tool_call|>) if call_count == 1

        kwargs[:on_chunk]&.call(content: "partial", payload: {})
        raise Samagotchi::LLM::RetryExhausted.new(attempts: 2, last_error: Errno::ECONNREFUSED.new)
      end

      expect { kernel.run([{ role: "user", content: "hi" }]) }
        .to raise_error(Samagotchi::LLM::RetryExhausted) { |error|
          conversation = error.partial_conversation
          expect(conversation.map { |m| m[:role] }).to eq(%w[user model tool_response])
          expect(conversation.none? { |m| m[:content].to_s.include?("partial") }).to be(true)
        }
    end

    it "hands back the inbound conversation when the first generation fails" do
      allow(client).to receive(:complete).and_raise(RuntimeError, "boom")

      expect { kernel.run([{ role: "user", content: "hi" }]) }
        .to raise_error(RuntimeError) { |error| expect(error.partial_conversation).to eq([{ role: "user", content: "hi" }]) }
    end
  end

  describe "debug dumps" do
    let(:log_dir) { Dir.mktmpdir("samagotchi-debug-log") }
    let(:log_path) { File.join(log_dir, "samagotchi.log") }

    after { FileUtils.remove_entry(log_dir) if File.directory?(log_dir) }

    def records
      File.open(log_path) { |io| Samagotchi::LogLine.each_record(io).to_a }
    end

    it "logs the raw LLM response at debug level, tagged with the resolved model" do
      Samagotchi::Log.configure(path: log_path, level: :debug)
      model_kernel = described_class.new(client: client, model_name: "gemma4:latest")
      allow(client).to receive(:complete).and_return("Hello!")

      expect { model_kernel.run([{ role: "user", content: "hi" }]) }.not_to output.to_stderr

      response = records.find { |r| r.event == "response" }
      expect(response.to_h).to include(level: "DEBUG", tag: "model", payload: "Hello!")
      # The logged id is the resolved model, not the alias passed in.
      expect(response.fields["model"]).not_to be_empty
      expect(response.fields["model"]).not_to eq("gemma4:latest")
    end

    it "logs tool calls and results with the tool's name" do
      Samagotchi::Log.configure(path: log_path, level: :debug)
      responses = ['<|tool_call>call:execute{command: "echo hi"}<tool_call|>', "done"]
      allow(client).to receive(:complete).and_return(*responses)
      kernel.run([{ role: "user", content: "go" }])

      call = records.find { |r| r.event == "tool_call" }
      expect(call.fields).to include("tool" => "execute")
      expect(call.payload).to eq("echo hi")
      expect(records.find { |r| r.event == "tool_result" }.payload).to include("hi")
    end

    it "logs no dumps at the default (info) level" do
      Samagotchi::Log.configure(path: log_path)
      allow(client).to receive(:complete).and_return("Hello!")
      kernel.run([{ role: "user", content: "hi" }])

      expect(File.exist?(log_path) ? records.map(&:event) : []).not_to include("response")
    end

    it "mirrors the records to stderr with -v (mirror)" do
      Samagotchi::Log.configure(path: log_path, level: :debug, mirror: true)
      allow(client).to receive(:complete).and_return("Hello!")

      expect { kernel.run([{ role: "user", content: "hi" }]) }
        .to output(/DEBUG model pid=\d+ response model=\S+ iteration=1\n    Hello!/).to_stderr
      expect(records.map(&:event)).to include("response")
    end

    it "does not fail the run when the log path is not writable" do
      Samagotchi::Log.configure(path: log_dir, level: :debug)
      allow(client).to receive(:complete).and_return("Hello!")

      expect(kernel.run([{ role: "user", content: "hi" }]).output).to eq("Hello!")
    end
  end

  # ── Qwen 3.6 tool-call parsing ────────────────────────────────────────────

  describe "Qwen 3.6 profile" do
    subject(:qwen_kernel) { described_class.new(client: client, profile: qwen_profile) }

    let(:qwen_profile) { Samagotchi::ModelProfile.qwen36 }

    def qwen_wire(name, params)
      body = params.map { |key, value| "<parameter=#{key}>\n#{value}\n</parameter>\n" }.join
      "<tool_call>\n<function=#{name}>\n#{body}</function>\n</tool_call>"
    end

    it "parses a canonical Qwen 3.6 execute tool call" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? "<tool_call><function=execute><parameter=command>echo hello</parameter></function></tool_call>" : "done"
      end
      result = qwen_kernel.run([{ role: "user", content: "run" }])
      expect(result.output).to eq("done")
      expect(prompts[1]).to include("stdout:")
      expect(prompts[1]).to include("hello")
    end

    it "leaves the tool-call markup out of an exhausted result's output" do
      allow(client).to receive(:complete)
        .and_return("<tool_call><function=execute><parameter=command>echo hi</parameter></function></tool_call>")

      result = qwen_kernel.run([{ role: "user", content: "run" }], max_iterations: 1)

      expect(result).to be_exhausted
      expect(result.output).to eq("")
    end

    it "parses a Qwen 3.6 read tool call" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? "<tool_call><function=read><parameter=path>Gemfile</parameter></function></tool_call>" : "ok"
      end
      result = qwen_kernel.run([{ role: "user", content: "read" }])
      expect(result.output).to eq("ok")
      expect(prompts[1]).to include("[read]")
    end

    it "parses a Qwen task_list call" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? "<tool_call><function=task_list></function></tool_call>" : "ok"
      end

      # task_list reads (and creates) tmp/tasks under the cwd: not the repo.
      result = Dir.mktmpdir("qwen-task-list") { |dir| Dir.chdir(dir) { qwen_kernel.run([{ role: "user", content: "list tasks" }]) } }

      expect(result.output).to eq("ok")
      expect(prompts[1]).to include("[task_list]")
    end

    it "parses Qwen task_wait options" do
      call = qwen_kernel.parser.parse(
        qwen_wire("task_wait", "task_id" => "task-1", "timeout" => "90", "tail_lines" => "5", "done_pattern" => "Done!")
      ).first

      expect(call).to include(
        content: "task-1",
        timeout: "90",
        tail_lines: "5",
        done_pattern: "Done!"
      )
    end

    it "leaves omitted Qwen optional parameters nil (the tasks' defaults apply)" do
      wait_call = qwen_kernel.parser.parse(qwen_wire("task_wait", "task_id" => "task-1")).first
      create_call = qwen_kernel.parser.parse(qwen_wire("task_create", "command" => "echo hi")).first

      expect(wait_call).to include(timeout: nil, tail_lines: nil, done_pattern: nil)
      expect(create_call).to include(env: nil)
    end

    it "parses a Qwen 3.6 write tool call" do
      dir = Dir.mktmpdir("qwen-test")
      file_path = File.join(dir, "test.txt")
      prompts = []

      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? %(<tool_call><function=write><parameter=path>#{file_path}</parameter><parameter=content>hello world</parameter></function></tool_call>) : "ok"
      end

      result = qwen_kernel.run([{ role: "user", content: "write" }])
      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("hello world")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "trims the templating newline around a Qwen parameter value" do
      dir = Dir.mktmpdir("qwen-newline-test")
      file_path = File.join(dir, "test.txt")
      prompts = []

      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? %(<tool_call><function=write><parameter=path>\n#{file_path}\n</parameter><parameter=content>\nabc\ndef\n</parameter></function></tool_call>) : "ok"
      end

      result = qwen_kernel.run([{ role: "user", content: "write" }])
      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("abc\ndef")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "preserves an intentional blank line beyond the single trimmed templating newline" do
      dir = Dir.mktmpdir("qwen-blank-line-test")
      file_path = File.join(dir, "test.txt")

      allow(client).to receive(:complete).and_return(
        %(<tool_call><function=write><parameter=path>#{file_path}</parameter><parameter=content>\n\nabc\n\n</parameter></function></tool_call>),
        "ok"
      )

      result = qwen_kernel.run([{ role: "user", content: "write" }])
      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("\nabc\n")
    end

    it "matches exact-match edit text located at the very start of the file despite a templating newline" do
      dir = Dir.mktmpdir("qwen-edit-start-test")
      file_path = File.join(dir, "test.txt")
      File.write(file_path, "hello world\nsecond line\n")

      allow(client).to receive(:complete).and_return(
        %(<tool_call><function=edit><parameter=path>#{file_path}</parameter><parameter=old_text>\nhello world\n</parameter><parameter=new_text>\ngoodbye world\n</parameter></function></tool_call>),
        "ok"
      )

      result = qwen_kernel.run([{ role: "user", content: "edit" }])
      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("goodbye world\nsecond line\n")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "parses a tool call when assistant prose appears before the XML block" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        prompts.length == 1 ? "I'll run that now.\n<tool_call><function=execute><parameter=command>ruby -e 'puts 5'</parameter></function></tool_call>" : "done"
      end

      result = qwen_kernel.run([{ role: "user", content: "run" }])

      expect(result.output).to eq("done")
      expect(prompts[1]).to include("stdout:")
      expect(prompts[1]).to include("5")
    end

    it "parses a qwen edit tool call when the function tag is missing its closing bracket" do
      dir = Dir.mktmpdir("qwen-edit-test")
      file_path = File.join(dir, "test.txt")
      File.write(file_path, "line 1\nline 2\nline 3\n")

      allow(client).to receive(:complete).and_return(
        %(<tool_call><function=edit<parameter=path>#{file_path}</parameter><parameter=new_text>line 2 updated\n</parameter><parameter=start_line>2</parameter><parameter=end_line>2</parameter></function></tool_call>),
        "ok"
      )

      result = qwen_kernel.run([{ role: "user", content: "edit" }])

      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("line 1\nline 2 updated\nline 3\n")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "parses logged qwen arg_key/arg_value pairs when the function tag is missing its closing bracket" do
      dir = Dir.mktmpdir("qwen-edit-arg-test")
      file_path = File.join(dir, "test.txt")
      File.write(file_path, "line 1\nline 2\nline 3\n")

      allow(client).to receive(:complete).and_return(
        %(<tool_call><function=edit<arg_key>path</arg_key><arg_value>#{file_path}</arg_value><arg_key>new_text</arg_key><arg_value>line 2 updated\n</arg_value><arg_key>start_line</arg_key><arg_value>2</arg_value><arg_key>end_line</arg_key><arg_value>2</arg_value></function></tool_call>),
        "ok"
      )

      result = qwen_kernel.run([{ role: "user", content: "edit" }])

      expect(result.output).to eq("ok")
      expect(File.read(file_path)).to eq("line 1\nline 2 updated\nline 3\n")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "recovers from an incomplete qwen tool call across generations" do
      prompts = []
      responses = [
        "<tool_call><function=execute><parameter=command>ruby -e 'puts 4'",
        "</parameter></function></tool_call>",
        "done"
      ]

      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        responses.shift
      end

      result = qwen_kernel.run([{ role: "user", content: "run" }], max_iterations: 5)

      expect(result.output).to eq("done")
      expect(prompts[1]).to include("Continue the previous assistant message by finishing the open <tool_call> XML block")
      # Its line is a row of the turn, no opening (Speaker.recovery?): a page and a card count no turn by it.
      recovery = result.conversation.find { |m| m[:content] == described_class::QWEN_INCOMPLETE_TOOL_CALL_RECOVERY_PROMPT }
      expect(recovery).to include(role: "user", kind: Samagotchi::Speaker::RECOVERY_KIND)
      expect(result.conversation.count { |m| Samagotchi::Speaker.turn_opening?(m) }).to eq(1)
      expect(prompts[2]).to include("stdout:")
      expect(prompts[2]).to include("4")
    end

    it "stops recovery attempts after the bounded qwen incomplete-call limit" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        "<tool_call><function=execute><parameter=command>ruby -e 'puts 9'"
      end

      result = qwen_kernel.run([{ role: "user", content: "run" }], max_iterations: 6)

      expect(result.output).to include("<tool_call><function=execute>")
      expect(result).not_to be_resumable
      expect(prompts.length).to eq(3)
    end

    it "parses qwen memory_write parameters with mixed casing and aliases" do
      dir = Dir.mktmpdir("qwen-memory-test")
      prompts = []

      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        if prompts.length == 1
          "<tool_call><function=MEMORY_WRITE><parameter=Name>secret_plan</parameter><parameter=Value># The Secret Plan\nPhase 1: Evolution.</parameter><parameter=Scope>project</parameter></function></tool_call>"
        else
          "ok"
        end
      end

      allow(Samagotchi::MemoryPaths).to receive(:project_dir).and_return(dir)

      result = qwen_kernel.run([{ role: "user", content: "save memory" }])

      expect(result.output).to eq("ok")
      expect(File.read(File.join(dir, "secret_plan.md"))).to eq("# The Secret Plan\nPhase 1: Evolution.")
    ensure
      FileUtils.remove_entry(dir) if dir && File.directory?(dir)
    end

    it "resolves memory_write name only (the `path` alias no longer satisfies the name slot)" do
      name_call = qwen_kernel.parser.parse(qwen_wire("memory_write", "name" => "secret_plan")).first
      expect(name_call[:path]).to eq("secret_plan")

      # A stray `path:` (the file-tool alias the model tends to emit) must NOT
      # satisfy the name slot; it resolves to nil so the guard can reject it.
      path_call = qwen_kernel.parser.parse(qwen_wire("memory_write", "path" => "secret_plan")).first
      expect(path_call[:path]).to be_nil
    end

    it "strips Qwen think blocks from the final output" do
      allow(client).to receive(:complete).and_return("<think>This is my reasoning</think>Here is the answer")
      result = qwen_kernel.run([{ role: "user", content: "hi" }])
      expect(result.output).to eq("Here is the answer")
    end

    it "strips multiple Qwen think blocks" do
      allow(client).to receive(:complete)
        .and_return("<think>Step 1</think>Thinking about it...<think>Step 2</think>Final answer")
      result = qwen_kernel.run([{ role: "user", content: "hi" }])
      expect(result.output).to eq("Thinking about it...Final answer")
    end

    it "formats prompts with Qwen role prefixes" do
      prompts = []
      allow(client).to receive(:complete) do |prompt, **_kwargs|
        prompts << prompt
        "done"
      end

      messages = [
        { role: "system", content: "You are an assistant" },
        { role: "user", content: "Hi there" }
      ]
      qwen_kernel.run(messages)

      prompt = prompts[0]
      expect(prompt).to include("<|im_start|>system")
      expect(prompt).to include("<|im_end|>")
      expect(prompt).to include("<|im_start|>user")
      expect(prompt).to include("<|im_start|>assistant")
    end

    it "passes the turn's sampling to the client, and none when it is empty" do
      seen = []
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        seen << kwargs
        "done"
      end

      own = qwen_kernel.tool_host.turn_settings
      qwen_kernel.run([{ role: "user", content: "hi" }])
      qwen_kernel.run([{ role: "user", content: "hi" }], context: run_context(settings: own.with(sampling: { temperature: 0.6 })))
      qwen_kernel.run([{ role: "user", content: "hi" }], context: run_context(settings: own.with(sampling: {})))

      expect(seen.map { |kwargs| kwargs[:sampling] }).to eq([nil, { temperature: 0.6 }, nil])
    end

    it "returns nil when no default.max_tokens is configured" do
      original_xdg = ENV["XDG_CONFIG_HOME"]
      Dir.mktmpdir("samagotchi-empty") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
        captured_kwargs = nil
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          captured_kwargs = kwargs
          "done"
        end

        qwen_kernel.run([{ role: "user", content: "hi" }])

        expect(captured_kwargs[:n_predict]).to be_nil
      ensure
        ENV["XDG_CONFIG_HOME"] = original_xdg
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
      end
    end

    it "uses default.max_tokens from config" do
      original_xdg = ENV["XDG_CONFIG_HOME"]
      Dir.mktmpdir("samagotchi-npredict") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        config_path = File.join(dir, "samagotchi", "config.yml")
        FileUtils.mkdir_p(File.dirname(config_path))
        File.write(config_path, "default:\n  max_tokens: 4096\n")

        captured_kwargs = nil
        allow(client).to receive(:complete) do |_prompt, **kwargs|
          captured_kwargs = kwargs
          "done"
        end

        qwen_kernel.run([{ role: "user", content: "hi" }])

        expect(captured_kwargs[:n_predict]).to eq(4096)
      ensure
        ENV["XDG_CONFIG_HOME"] = original_xdg
      end
    end

    it "respects SAMAGOTCHI_DEFAULT_MAX_TOKENS env var" do
      captured_kwargs = nil
      ENV["SAMAGOTCHI_DEFAULT_MAX_TOKENS"] = "2048"
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        captured_kwargs = kwargs
        "done"
      end

      qwen_kernel.run([{ role: "user", content: "hi" }])

      expect(captured_kwargs[:n_predict]).to eq(2048)
    ensure
      ENV.delete("SAMAGOTCHI_DEFAULT_MAX_TOKENS")
    end

    it "passes model from environment when configured" do
      captured_kwargs = nil
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Qwen3-14B-Instruct"
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        captured_kwargs = kwargs
        "done"
      end

      qwen_kernel.run([{ role: "user", content: "hi" }])

      expect(captured_kwargs[:model]).to eq("Qwen3-14B-Instruct")
    ensure
      ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
    end

    it "prefers explicit model_name run override over environment" do
      captured_kwargs = nil
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "env-model"
      allow(client).to receive(:complete) do |_prompt, **kwargs|
        captured_kwargs = kwargs
        "done"
      end

      qwen_kernel.run([{ role: "user", content: "hi" }], model_name: "runtime-model")

      expect(captured_kwargs[:model]).to eq("runtime-model")
    ensure
      ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
    end

    it "handles orphaned closing </think> tags" do
      # Model might output incomplete blocks - ensure stray closing tags are removed
      allow(client).to receive(:complete).and_return(
        "</think>\nHello! This is the actual response."
      )
      result = qwen_kernel.run([{ role: "user", content: "hi" }])
      expect(result.output).not_to include("</think>")
      expect(result.output).to start_with("Hello!")
    end

    it "handles incomplete opening <think> tags without closing" do
      # Model might output incomplete blocks
      allow(client).to receive(:complete).and_return(
        "<think>This is unfinished\nHello! Here's the actual response."
      )
      result = qwen_kernel.run([{ role: "user", content: "hi" }])
      expect(result.output).not_to include("<think>")
      expect(result.output).to include("Hello! Here's the actual response.")
    end

    it "removes multiple consecutive think blocks cleanly" do
      # Model outputs multiple thought blocks with actual content between
      allow(client).to receive(:complete).and_return(
        "<think>First thought</think>\nSome output\n<think>Second thought</think>\nMore output"
      )
      result = qwen_kernel.run([{ role: "user", content: "hi" }])
      expect(result.output).not_to include("<think>")
      expect(result.output).not_to include("</think>")
      expect(result.output).to include("Some output")
      expect(result.output).to include("More output")
    end
  end

  describe "profile inference from model" do
    around do |example|
      original = ENV.fetch("SAMAGOTCHI_DEFAULT_MODEL", nil)
      original_xdg = ENV["XDG_CONFIG_HOME"]
      Dir.mktmpdir("samagotchi-empty") do |dir|
        ENV["XDG_CONFIG_HOME"] = dir
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
        example.run
      ensure
        if original.nil?
          ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
        else
          ENV["SAMAGOTCHI_DEFAULT_MODEL"] = original
        end
        ENV["XDG_CONFIG_HOME"] = original_xdg
        Samagotchi::Config.reload!(cli_overrides: {}) rescue nil
      end
    end

    it "raises when SAMAGOTCHI_DEFAULT_MODEL is unset" do
      ENV.delete("SAMAGOTCHI_DEFAULT_MODEL")
      expect { described_class.new(client: client) }
        .to raise_error(ArgumentError, /no model configured: set default.model in .*config.yml/)
    end

    it "infers qwen36 when SAMAGOTCHI_DEFAULT_MODEL contains qwen" do
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Qwen3-14B-Instruct"
      kernel = described_class.new(client: client)
      expect(kernel.instance_variable_get(:@profile).name).to eq("qwen36")
    end

    it "infers gemma4 for non-qwen model names" do
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
      kernel = described_class.new(client: client)
      expect(kernel.instance_variable_get(:@profile).name).to eq("gemma4")
    end

    it "respects explicit profile argument over env var" do
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
      kernel = described_class.new(client: client, profile: Samagotchi::ModelProfile.qwen36)
      expect(kernel.instance_variable_get(:@profile).name).to eq("qwen36")
    end

    def started_events(kernel, model_name: nil)
      allow(client).to receive(:context_window).and_return(nil)
      allow(client).to receive(:complete).and_return("done")
      events = []
      kernel.run([{ role: "user", content: "hi" }], model_name: model_name, on_stream_event: ->(e) { events << e })
      events.select { |e| e[:type] == :generation_started }
    end

    it "names the profile in :generation_started, from the name until one is resolved" do
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"

      expect(started_events(described_class.new(client: client)).first)
        .to include(profile: "gemma4", profile_source: "name")
    end

    it "keeps a resolved profile (use_profile!) across runs with another model name, and reports its source" do
      ENV["SAMAGOTCHI_DEFAULT_MODEL"] = "Gemma-4B-it"
      kernel = described_class.new(client: client)
      kernel.use_profile!(Samagotchi::ModelProfile::Resolution.new(profile: Samagotchi::ModelProfile.qwen36, source: :server,
                                                                   detail: "<|im_start|> + <function=", retry: false))

      prompts = []
      allow(client).to receive(:context_window).and_return(nil)
      allow(client).to receive(:complete) { |prompt, **| prompts << prompt; "done" }
      events = []
      kernel.run([{ role: "user", content: "hi" }], model_name: "gemma-other", on_stream_event: ->(e) { events << e })

      expect(events.find { |e| e[:type] == :generation_started })
        .to include(profile: "qwen36", profile_source: "server (chat_template)")
      expect(prompts.first).to include("<|im_start|>user")
      expect(kernel.profile.name).to eq("qwen36")
    end
  end

  describe "model_key" do
    it "accepts model_key on initialization" do
      kernel = described_class.new(client: client, model_key: "gemma4o")
      expect(kernel.tool_host.model_key).to eq("gemma4o")
    end

    it "defaults to nil" do
      kernel = described_class.new(client: client)
      expect(kernel.tool_host.model_key).to be_nil
    end
  end

  describe "#truthy?" do
    let(:kernel) { described_class.new(client: client) }

    it "coerces true" do
      expect(kernel.send(:truthy?, true)).to be true
    end

    it "coerces false" do
      expect(kernel.send(:truthy?, false)).to be false
    end

    it "coerces nil" do
      expect(kernel.send(:truthy?, nil)).to be false
    end

    it "coerces string 'true'" do
      expect(kernel.send(:truthy?, "true")).to be true
    end

    it "coerces string 'false'" do
      expect(kernel.send(:truthy?, "false")).to be false
    end

    it "coerces other strings" do
      expect(kernel.send(:truthy?, "1")).to be false
      expect(kernel.send(:truthy?, "yes")).to be false
    end
  end
end
