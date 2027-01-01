# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/session"
require_relative "support/test_backend"

# ToolHost#cut_llm_context!: chi's own cut (LLMContextCut) with what the turn's
# context says of its session: its folder, its pins, its tasks, its steps to protect.
RSpec.describe Samagotchi::ToolHost, "#cut_llm_context!" do
  around { |example| Dir.mktmpdir("chi-host-cut") { |dir| (@dir = File.realpath(dir)) && example.run } }

  let(:host) { test_tool_host }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: @dir).tap do |made|
      made.working_set_pins = [Samagotchi::WorkingSetPin.new(kind: "file", key: File.join(@dir, "cart_1.rb"))]
    end
  end
  let(:context) do
    llm_context = Samagotchi::LLMContextStrategy::Resolved.new(layers: [], strategy: :none, source: :config, protect_steps: 2)
    run_context(settings: Samagotchi::LLM::TurnSettings.none.with(llm_context: llm_context, model_name: "m"), tools: host.tools)
      .with(cwd: @dir, session_dir: File.join(@dir, "session"), session: session)
  end
  let(:conversation) do
    [{ role: "user", content: "go" },
     *(1..3).flat_map { |n| step(n, "read", { "path" => "cart_#{n}.rb" }, "r" * 4000) },
     *step(4, "execute", { "command" => "make" }, "still running: task_id=task-77\n#{"x" * 4000}"),
     *step(5, "execute", { "command" => "ls" }, "x" * 4000),
     *(6..9).flat_map { |n| step(n, "execute", { "command" => "ls #{n}" }, "y" * 4000) },
     *step(10, "edit", { "path" => "cart_2.rb", "old_text" => "a", "new_text" => "b" }, "edited")]
  end

  def step(n, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ id: "c#{n}", name: name, arguments: args }] },
     { role: "tool_response", content: "[#{name}]\n#{output}", tool_call_id: "c#{n}", tool_ids: ["t#{n}"] }]
  end

  it "keeps the pinned, the being edited and the running, and saves in the session's folder" do
    allow(Samagotchi::Tools::TaskRuntime).to receive(:running_created_in).and_return([{ id: "task-77", command: "make" }])
    limit = Samagotchi::LLMContextCut::Limit.new(tokens: 1000, why: :window)

    expect(host.cut_llm_context!(conversation, context, limit: limit, size: 9000)).to be(true)
    expect(conversation.flat_map { |entry| Samagotchi::LLMContextEdit.on(entry).keys }).to eq(%w[t3 t5])
    expect(Dir.children(File.join(@dir, "session", "tool_output", "cut")).size).to eq(1)
  end
end
