# frozen_string_literal: true

require "samagotchi/task_transcript"

RSpec.describe Samagotchi::TaskTranscript do
  describe ".created_ids_in" do
    it "reads task_create results when another tool output contains invalid UTF-8" do
      content = "[task_create]\ntask_id: task-1\n\n---\n\n[execute]\n".b + "\xFF".b
      content.force_encoding(Encoding::UTF_8)

      expect(described_class.created_ids_in([{ role: "tool_response", content: content }])).to eq(["task-1"])
    end

    # A `!` line past its limit: its message names the task in a field.
    it "reads the task a user's ! line became from its field, live and as saved, in order" do
      messages = [{ role: "tool_response", content: "[task_create]\ntask_id: t-1" },
                  { role: "user", content: "!(npm run dev)\n…", described_class::SHELL_KEY => "t-2" },
                  { "role" => "user", "content" => "!(ls)", "task_id" => "t-3" }]

      expect(described_class.created_ids_in(messages)).to eq(%w[t-1 t-2 t-3])
    end

    it "takes no id from what a user message says, nor from the field of another role's" do
      text = "Still running at the 120s limit: moved to a background task, not killed.\ntask_id: 20261223101500-3f9a2c1d"
      messages = [{ role: "user", content: text }, { role: "user", content: "!(cat log)\n#{text}" },
                  { role: "user", content: "[task_create]\ntask_id: t-1", task_id: { "a" => 1 } },
                  { role: "model", content: "hi", task_id: "t-2" }]

      expect(described_class.created_ids_in(messages)).to eq([])
    end
  end

  describe ".created_id" do
    it "reads task_create ids before invalid UTF-8 in the output" do
      text = "task_id: task-1\n\xFF".b.force_encoding(Encoding::UTF_8)

      expect(described_class.created_id("task_create", text)).to eq("task-1")
    end
  end
end
