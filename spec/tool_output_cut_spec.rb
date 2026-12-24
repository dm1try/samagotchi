# frozen_string_literal: true

require "json"
require "samagotchi/tool_output_cut"
require "samagotchi/tool_output_files"
require "samagotchi/tools/read"

RSpec.describe Samagotchi::ToolOutputCut do
  # The shared cases (the web's turn_html.test.js runs the same file
  # against its EXIT_LINE twin).
  describe "EXIT_LINE" do
    JSON.parse(File.read(File.expand_path("fixtures/exit_lines.json", __dir__)))["rows"].each do |row|
      it "reads #{row["text"].inspect} as #{row["exit_line"] ? "ending with" : "without"} an exit line" do
        expect(described_class::EXIT_LINE.match?(row["text"])).to be(row["exit_line"])
      end
    end
  end

  # The cap both loops and the worker's task notes cut to.
  describe ".max_chars" do
    it "takes the override, then max_tool_output_chars, and DEFAULT_MAX_CHARS for nothing or a non-positive value" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("max_tool_output_chars").and_return(4000)
      expect(described_class.max_chars(1234)).to eq(1234)
      expect(described_class.max_chars(nil)).to eq(4000)
      expect(described_class.max_chars(0)).to eq(described_class::DEFAULT_MAX_CHARS)

      allow(Samagotchi::Config).to receive(:get).with("max_tool_output_chars").and_return(nil)
      expect(described_class.max_chars(nil)).to eq(10_000)
      expect(described_class.max_chars("-5")).to eq(10_000)
    end
  end

  describe ".head" do
    it "keeps the head and ends with the cut line, the whole within the cap" do
      text = described_class.head("x" * 300, 100)
      expect(text).to end_with("[cut: #{text.index("\n[cut")} of 300 chars; read it in parts]")
      expect(text.length).to be <= 100
    end
  end

  describe "a read's cut (file_lines)" do
    def lines(first, last, end_line = nil) = Samagotchi::Tools::Read::TextResult::Lines.new(first: first, last: last, end_line: end_line)

    def cut(text, file_lines, cap: 200, lead: "[read]\n")
      described_class.apply(lead + text, cap: cap, tool: "read", text_at: lead.length, file_lines: file_lines).first
    end

    let(:text) { (1..100).map { |i| "row #{i}\n" }.join }

    it "names the last whole line shown, the file's last line and the line to read on from" do
      shown = cut(text, lines(1, 100))
      kept = shown.index("\n[cut: ")
      whole = shown[7...kept].count("\n")
      expect(whole).to be > 10
      expect(shown).to eq("#{"[read]\n#{text}"[0, kept]}\n[cut: #{kept} of #{text.length + 7} chars; " \
                          "lines 1-#{whole} of 100 shown; read on with start_line: #{whole + 1}]")
      expect(shown.length).to be <= 200
    end

    it "counts from the read's first line, and keeps an asked end_line" do
      expect(cut(text, lines(41, 140))).to match(/; lines 41-(\d+) of 140 shown; read on with start_line: \d+\]\z/)
      expect(cut(text, lines(41, 140, 140))).to match(/; lines 41-(\d+) of 41-140 shown; read on with start_line: \d+, end_line: 140\]\z/)
    end

    it "doesn't count a lead or a ran-as line as the file's" do
      plain = cut(text, lines(1, 100))
      ran_as = cut(text, lines(1, 100), cap: 222, lead: "ran as: read path=a.rb\n[read]\n")
      expect(ran_as[/lines .*/]).to eq(plain[/lines .*/])
    end

    it "keeps today's line when no whole line is shown, only the clamp note is cut, or it doesn't fit the cap" do
      expect(cut("x" * 300, lines(1, 1))).to end_with("chars; read it in parts]")
      expect(cut("#{"x" * 300}\nb\n", lines(1, 2))).to end_with("chars; read it in parts]")
      expect(cut("a\nb\n\n#{"n" * 300}", lines(1, 2))).to end_with("chars; read it in parts]")
      expect(cut(text, lines(1, 100), cap: 60)).to eq(described_class.head("[read]\n#{text}", 60))
    end
  end

  describe ".preview (a web row's output)" do
    let(:long) { "#{(1..300).map { |i| "line #{i}" }.join("\n")}\nexit: 0" }

    it "keeps a read's head, any other tool's head and tail, a short output whole" do
      expect(described_class.preview(long, cap: 500, tool: "read")).to eq(long[0, 500])
      text = described_class.preview(long, cap: 500, tool: "execute")
      expect(text).to start_with("line 1\n").and end_with("\nexit: 0")
      expect(text).to match(/^\[cut: \d+ of #{long.length} chars not shown\]$/)
      expect(text.length).to be <= 500
      expect(described_class.preview("short", cap: 500, tool: "execute")).to eq("short")
    end

    it "keeps the head when the cap leaves no room for a tail" do
      expect(described_class.preview(long, cap: 100, tool: "execute")).to eq(long[0, 100])
    end
  end

  describe "HEAD_CUT" do
    # LLMContextStale marks a partial read by it.
    it "matches the line head_line writes" do
      expect("abc#{described_class.head_line(3, 99)}").to match(described_class::HEAD_CUT)
    end

    it "matches the lines read_line writes, on their own line and last only" do
      [nil, 90].each do |end_line|
        lines = Samagotchi::Tools::Read::TextResult::Lines.new(first: 4, last: 90, end_line: end_line)
        line = described_class.read_line(3, 99, lines, 7)
        expect("abc#{line}").to match(described_class::HEAD_CUT)
        expect(described_class.cut_marker_line?(line)).to be(true)
        expect("abc#{line}\nmore").not_to match(described_class::HEAD_CUT)
      end
    end
  end

  describe "memory_line" do
    it "names the memory file and start_line, the whole within the cap, and is not a HEAD_CUT line" do
      line = described_class.memory_line(["/m/p", "/m/s"], single: true)
      text = described_class.head("z" * 400, 200, line: line)
      expect(text).to end_with("chars; the rest is in the memory's .md file in /m/p or /m/s: read it with start_line]")
      expect(text.length).to be <= 200
      expect(text).not_to match(described_class::HEAD_CUT)
      expect(described_class.apply("z" * 400, cap: 200, tool: "memory_read", line: line)).to eq([text, nil])
    end

    it "leaves read's line alone" do
      expect("z".*(400).then { described_class.head(_1, 200) }).to end_with("read it in parts]")
    end
  end

  it "cuts an unknown tool's output by the head" do
    expect(described_class.policy("some_plugin_tool")).to eq(:head)
    expect(described_class.apply("y" * 200, cap: 80, tool: "some_plugin_tool")).to eq([described_class.head("y" * 200, 80), nil])
  end

  it "names a child's reply file in a long delegate result's gap line, nothing saved" do
    reply = "session: c1\nstatus: answered\n---\n#{(1..800).map { |i| "finding #{i}" }.join("\n")}\nConclusion: ship it"
    text, saved = described_class.apply(reply, cap: 3000, tool: "delegate_result", ref: "/s/c1/output/1.txt",
                                               save: ->(_) { raise "not saved" })

    expect(text).to start_with("session: c1\nstatus: answered\n---\n")
    expect(text).to end_with("Conclusion: ship it")
    expect(text).to include("the child's whole reply is in /s/c1/output/1.txt: read it with start_line/end_line or rg it]")
    expect(saved).to be_nil
    expect(described_class.policy("delegate")).to eq(:head_tail_ref)
  end

  describe "an execute result" do
    let(:saved) { Samagotchi::ToolOutputFiles::Saved.new(path: "/state/s/tool_output/execute-abc.txt", bytes: 1, lines: 1) }

    def lines(prefix, count) = (1..count).map { |i| "#{prefix} #{i}" }.join("\n")

    it "gives a short stderr all it needs and stdout the rest" do
      output = "[execute]\nstdout:\n#{lines("out", 2000)}\nstderr:\n#{lines("err", 3)}\nexit: 0"
      text, = described_class.apply(output, cap: 4000, tool: "execute", save: ->(_, **) { saved })

      expect(text).to end_with("out 2000\nstderr:\nerr 1\nerr 2\nerr 3\nexit: 0")
      expect(text.scan(/^\[cut: /).size).to eq(1)
      expect(text.length).to be <= 4000
    end

    it "cuts a text with no stdout/stderr blocks (a hand-over) as one" do
      output = "[execute]\nStill running at the 120s limit\n#{lines("x", 2000)}"
      text, = described_class.apply(output, cap: 3000, tool: "execute", save: ->(_, **) { saved })

      expect(text).to start_with("[execute]\nStill running")
      expect(text).to end_with("x 2000")
      expect(text).to include("the output it printed is saved in /state/s/tool_output/execute-abc.txt")
    end

    it "reads a signal-killed command's exit line (\"exit: \" with no number) as its exit line" do
      expect(described_class.unfinished?("[execute]\nstdout:\nx\nexit: ")).to be(false)
      expect(described_class.unfinished?("[execute]\nexit:  (no output)")).to be(false)
      expect(described_class.unfinished?("[execute]\nstdout:\nx")).to be(true)

      output = "[execute]\nstdout:\n#{lines("out", 2000)}\nexit: "
      expect(described_class.execute_blocks(output).last.to).to eq(output.length - "\nexit: ".length)
      text, = described_class.apply(output, cap: 3000, tool: "execute", save: ->(_, **) { saved })
      expect(text).to end_with("out 2000\nexit: ")
      expect(text).to include("don't rerun the command")
    end

    it "counts the lines left out in the whole output, the first line 1" do
      output = "[execute]\nstdout:\n#{lines("l", 1000)}\nexit: 0"
      text, = described_class.apply(output, cap: 2000, tool: "execute", save: ->(_, **) { saved })
      first, last = text.match(/lines (\d+)-(\d+) of the saved file/).captures.map(&:to_i)
      shown = text.lines

      expect(shown[shown.index { |l| l.start_with?("[cut") } - 1]).to eq(output.lines[first - 2])
      expect(shown[shown.index { |l| l.start_with?("[cut") } + 1]).to eq(output.lines[last])
    end
  end
end
