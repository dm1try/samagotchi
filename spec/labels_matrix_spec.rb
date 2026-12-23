# frozen_string_literal: true

require "json"
require "samagotchi/terminal_ui"
require "samagotchi/served_model"
require "samagotchi/prompt_note"

# Shared contract: spec/shared/labels_matrix.json, the words the TUI and the
# web put on the same event. spec/web/public/labels_matrix.test.js reads the
# same file; edit it to change either side's words.
RSpec.describe "Shared labels matrix (TUI side)" do
  matrix = JSON.parse(File.read(File.expand_path("shared/labels_matrix.json", __dir__)))

  def self.cases(matrix, section) = matrix.fetch(section).fetch("cases")

  # The Ruby expectation of a case: its own, else the shared one.
  def expected(entry) = entry.key?("ruby") ? entry["ruby"] : entry["expected"]

  let(:fmt) do
    Class.new do
      include Samagotchi::TerminalUI::Formatting

      def color_output? = false
    end.new
  end

  let(:stop_mark) { matrix.fetch("cancel_reasons").fetch("mark") }

  def event(hash) = Samagotchi::TerminalUI::EventRenderer.symbolize(hash)

  cases(matrix, "cancel_reasons").each do |entry|
    it "names cancel reason #{entry["reason"].inspect}" do
      label = expected(entry)
      expect(fmt.turn_canceled_line(entry["reason"], nil)).to eq("#{stop_mark} turn canceled#{" (#{label})" if label}")
    end
  end

  cases(matrix, "cancelled_by").each do |entry|
    it "names who stopped a #{entry["reason"]} turn: #{entry["by"].inspect}" do
      expect(fmt.turn_canceled_line(entry["reason"], nil, by: entry["by"])).to eq("#{stop_mark} turn #{expected(entry)}")
    end
  end

  cases(matrix, "client_labels").each do |entry|
    it "labels a prompt from #{entry["client_id"].inspect}" do
      expect(fmt.prompt_line(entry["client_id"], "hi")).to eq("#{expected(entry)}> hi")
    end
  end

  cases(matrix, "hook_notice_labels").each do |entry|
    it "labels a notice from hook #{entry["hook"].inspect}" do
      line = Samagotchi::TerminalUI::EventRenderer.hook_notice_line({ hook: entry["hook"], text: "x" })
      expect(line).to eq("#{expected(entry)}> x")
    end
  end

  cases(matrix, "empty_retry_lines").each do |entry|
    it "words the empty-answer retry #{entry["event"].inspect}" do
      expect(fmt.format_empty_retry_line(event(entry["event"]))).to eq(expected(entry))
    end
  end

  cases(matrix, "steer_cut_lines").each do |entry|
    it "words the steer cut #{entry["event"].inspect}" do
      expect(fmt.format_steer_cut_line(event(entry["event"]))).to eq(expected(entry))
    end
  end

  cases(matrix, "steer_senders").each do |entry|
    it "names the steer sender #{entry["source"].inspect}" do
      expect(fmt.steer_sender(entry["source"])).to eq(expected(entry))
      who = expected(entry).empty? ? "plugin" : expected(entry)
      expect(fmt.format_steer_line(source: entry["source"], text: "go")).to eq("#{who}> nudged: go")
    end
  end

  cases(matrix, "empty_answer_lines").each do |entry|
    it "words the no-answer notice after #{entry["retries"]} retries#{" (refused)" if entry["refusal"]}" do
      # The terminal has its events with symbol keys (EventRenderer.symbolize).
      expect(fmt.format_empty_answer_line(entry["retries"], entry["refusal"]&.transform_keys(&:to_sym))).to eq(expected(entry))
    end
  end

  cases(matrix, "retry_lines").each do |entry|
    it "words the provider retry #{entry["event"].inspect}" do
      expect(fmt.format_generation_retry_line(event(entry["event"]))).to eq(expected(entry))
    end
  end

  cases(matrix, "reminder_lines").each do |entry|
    it "words the reminders #{entry["reminders"].inspect}" do
      reminders = Samagotchi::TerminalUI::EventRenderer.deep_symbolize_keys(entry["reminders"])
      expect(fmt.reminder_line(reminders)).to eq(expected(entry))
    end
  end

  cases(matrix, "served_model").each do |entry|
    it "tells #{entry["served"].inspect} served for #{entry["asked"].inspect} #{entry["differs"] ? "differs" : "is the same"}" do
      expect(Samagotchi::ServedModel.differs?(entry["asked"], entry["served"])).to eq(entry["differs"])
    end
  end

  cases(matrix, "speeds").each do |entry|
    it "words the speed #{entry["tps"].inspect} (#{entry["source"]})" do
      expect(fmt.speed_text(entry["tps"], entry["source"])).to eq(expected(entry))
    end
  end

  cases(matrix, "model_segments").each do |entry|
    it "words the per-model row #{entry["expected"]["label"].inspect}" do
      row = entry["row"]
      words = { "label" => fmt.model_segment_label(row), "tokens" => fmt.model_segment_tokens_text(row),
                "cost" => fmt.model_segment_cost_text(row), "prefill" => fmt.model_segment_prefill_text(row) }
      expect(words).to eq(expected(entry))
    end
  end

  cases(matrix, "costs").each do |entry|
    it "words the cost #{entry["cost"].inspect}" do
      expect(fmt.cost_text(entry["cost"], estimate: entry["estimate"] == true)).to eq(expected(entry))
    end
  end

  cases(matrix, "side_requests").each do |entry|
    it "words the side requests #{entry["side"].inspect}" do
      expect(fmt.side_requests_text(entry["side"])).to eq(expected(entry))
      symbols = entry["side"] && Samagotchi::TerminalUI::EventRenderer.deep_symbolize_keys(entry["side"])
      expect(fmt.side_requests_text(symbols)).to eq(expected(entry))
    end
  end

  cases(matrix, "memory_index").each do |entry|
    it "words the memory index #{entry["index"].inspect}" do
      expect(fmt.memory_index_text(entry["index"])).to eq(expected(entry))
      symbols = entry["index"]&.to_h { |scope, figures| [scope.to_sym, figures.transform_keys(&:to_sym)] }
      expect(fmt.memory_index_text(symbols)).to eq(expected(entry))
    end
  end

  cases(matrix, "prompt_notes").each do |entry|
    it "words the prompt notes #{entry["notes"].inspect}" do
      expect(Samagotchi::PromptNote.text(entry["notes"])).to eq(expected(entry))
      symbols = Array(entry["notes"]).map { |note| note.transform_keys(&:to_sym) }
      expect(Samagotchi::PromptNote.text(symbols)).to eq(expected(entry))
    end
  end
end
