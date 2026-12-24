# frozen_string_literal: true

require "samagotchi/kernel_loop"
require "samagotchi/tool_runner"
require "tmpdir"
require "support/test_kernel"

# A web_fetch has no parts, so a cut one saves the whole text and names the
# file and the line to read on from (ToolOutputCut's :head_file).
RSpec.describe "a cut web_fetch" do
  around { |example| Dir.mktmpdir { |dir| (@dir = dir) && example.run } }

  let(:kernel) { Samagotchi::KernelLoop.new(client: instance_double(Samagotchi::Client), model_name: "test-model") }
  let(:pattern) do
    /\n\[cut: (\d+) of (\d+) chars; (.+) saved in (\S+) \((\d+) bytes, (\d+) lines(, long ones wrapped)?\): read it with start_line: (\d+) or rg it\]\z/
  end
  let(:words) { (1..9000).map { |i| "wörd#{i}" }.join(" ") }

  def run(call, cap: 10_000, session_dir: @dir)
    Samagotchi::ToolRunner.new(kernel.tool_host).run(call, context: run_context(tools: kernel.tool_host.tools, session_dir: session_dir),
                                                 iteration: 1, call_index: 1, call_count: 1, on_stream_event: nil, max_tool_output_chars: cap)
  end

  def fetch(body, type: "text/html", **opts)
    stub_request(:get, "https://example.com/").to_return(status: 200, body: body, headers: { "Content-Type" => type })
    run({ name: "web_fetch", content: "https://example.com/" }, **opts)
  end

  def html(text) = "<html><body>#{text}</body></html>"

  it "keeps the head, saves the whole page past web_fetch's own limit, and names the line to read on from" do
    result = fetch(html(words))
    cut = result.capped_output.match(pattern)

    expect(result.capped_output.length).to be <= 10_000
    expect(cut[2].to_i).to eq("[web_fetch]\n#{words}".length)
    expect(cut[3]).to eq("the whole text is")
    expect(result.output_file).to eq(cut[4])
    expect(File.dirname(cut[4])).to eq(File.join(@dir, "tool_output"))
    saved = File.read(cut[4])
    expect(saved.tr("\n", " ")).to eq(words)
    expect(saved.lines.map(&:length).max).to be <= 501
    expect([saved.bytesize, saved.lines.size]).to eq([cut[5].to_i, cut[6].to_i])

    shown = result.capped_output.delete_prefix("[web_fetch]\n").sub(pattern, "")
    expect(words).to start_with(shown)
    before = saved.lines.first(cut[8].to_i - 1).join
    expect(before.length).to be_between(shown.length - 501, shown.length)
  end

  it "lets read take the rest, following the lines to the end" do
    cut = fetch(html(words)).capped_output.match(pattern)
    from = cut[8].to_i
    text = File.read(cut[4]).lines.first(from - 1).join
    while from
      part = run({ name: "read", content: cut[4], start_line: from }).capped_output.delete_prefix("[read]\n")
      on = part.match(/lines (\d+)-(\d+) of \d+ shown; read on with start_line: (\d+)\]\z/)
      text << (on ? part.lines.first(on[2].to_i - on[1].to_i + 1).join : part)
      from = on && on[3].to_i
    end
    expect(text.tr("\n", " ")).to eq(words)
  end

  it "saves a plain text as it is, and gives the same text for the same page" do
    text = (1..2000).map { |i| "row #{i}\n" }.join
    first = fetch(text, type: "text/plain").capped_output
    cut = first.match(pattern)

    expect(cut[7]).to be_nil
    expect(File.read(cut[4])).to eq(text)
    shown = first.delete_prefix("[web_fetch]\n").sub(pattern, "")
    expect(cut[8].to_i).to eq(shown.count("\n") + 1)
    expect(fetch(text, type: "text/plain").capped_output).to eq(first)
  end

  it "says so when the text can't be saved or the limit leaves no room for the path" do
    expect(fetch(html(words), session_dir: nil).capped_output).to end_with(" chars; the rest wasn't saved (no session)]")
    expect(fetch(html(words), cap: 150).capped_output).to end_with(" chars; the rest wasn't saved (max_tool_output_chars is too small)]")
    expect(Dir.glob(File.join(@dir, "**", "*.txt"))).to be_empty

    allow(Samagotchi::AtomicFile).to receive(:write).and_raise(Errno::ENOSPC)
    result = fetch(html(words))
    expect(result.capped_output).to end_with(" chars; the rest wasn't saved (Errno::ENOSPC)]")
    expect(result.output_file).to be_nil
  end

  it "says how much is saved of a text past SAVED_MAX_CHARS" do
    stub_const("Samagotchi::ToolOutputCut::SAVED_MAX_CHARS", 20_000)
    cut = fetch(html(words)).capped_output.match(pattern)

    expect(cut[3]).to eq("its first 20000 chars are")
    expect(File.read(cut[4]).tr("\n", " ")).to eq(words[0, 20_000])
  end

  it "names the file for a page past web_fetch's own limit when the output cap is larger, and shows no more of it" do
    result = fetch(html(words), cap: 100_000)
    cut = result.capped_output.match(pattern)
    shown = result.capped_output.delete_prefix("[web_fetch]\n").sub(pattern, "")

    expect(words).to start_with(shown)
    expect(shown.bytesize).to be_between(32_000, Samagotchi::Tools::WebFetch::MAX_OUTPUT_BYTES)
    expect(File.read(cut[4]).tr("\n", " ")).to eq(words)
    expect(File.read(cut[4]).lines.first(cut[8].to_i - 1).join.length).to be_between(shown.length - 501, shown.length)
    expect(result.truncated).to be(true)
    expect(fetch(html(words), cap: 100_000, session_dir: nil).capped_output)
      .to eq("[web_fetch]\n#{shown}\n[cut: #{shown.length + 12} of #{words.length + 12} chars; the rest wasn't saved (no session)]")
  end

  it "saves no more than a plain read of the file takes, at any width of character" do
    ["漢", "🙂", "🙂 "].each do |chars|
      cut = fetch(html(chars * 600_000)).capped_output.match(pattern)
      expect(cut[3]).to eq("its first 500000 chars are")
      expect(cut[5].to_i).to be < Samagotchi::Tools::Read::DEFAULT_HARD_MAX_BYTES
      expect(run({ name: "read", content: cut[4] }).capped_output).to start_with("[read]\ntruncated=true\n")
    end
  end

  it "leaves a page within the limit as it is, with nothing saved" do
    result = fetch(html("hello there"))
    expect(result.capped_output).to eq("[web_fetch]\nhello there")
    expect(Dir.children(@dir)).to be_empty
  end

  describe "ToolOutputFiles.wrap" do
    let(:files) { Samagotchi::ToolOutputFiles }

    it "breaks only long lines, at a space or inside a longer word, and finds a char's line again" do
      rng = Random.new(7)
      40.times do
        text = Array.new(rng.rand(1..6)) do
          Array.new(rng.rand(0..300)) { %w[é 漢].sample(random: rng) * rng.rand(rng.rand(40).zero? ? 1300 : 9) }.join(" ")
        end.join(["\n", "\r\n"].sample(random: rng))
        wrapped = files.wrap(text)
        expect(wrapped.lines.map { |line| line.delete_suffix("\n").length }.max.to_i).to be <= 500
        expect(wrapped.delete(" \n")).to eq(text.delete(" \n"))
        next if text.empty?

        at = rng.rand(text.length)
        line = files.wrapped_line_at(text, wrapped, at)
        before = wrapped.lines.first(line - 1).join.delete(" \n").length
        upto = wrapped.lines.first(line).join.delete(" \n").length
        expect(text[0, at].delete(" \n").length).to be_between(before, upto)
      end
    end

    it "leaves a line of 500 chars, and one of 501, to the rule" do
      expect(files.wrap("a" * 500)).to eq("a" * 500)
      expect(files.wrap("a" * 501)).to eq("#{"a" * 500}\na")
      expect(files.wrap("#{"a" * 500} b")).to eq("#{"a" * 500}\nb")
    end
  end
end
