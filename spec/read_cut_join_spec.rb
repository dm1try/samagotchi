# frozen_string_literal: true

require "samagotchi/kernel_loop"
require "samagotchi/tool_runner"
require "tmpdir"
require "support/test_kernel"

# A cut read's last line names the call that reads on (ToolOutputCut.read_line).
# Following it to the end gives the file's lines, none missing or repeated.
RSpec.describe "reading on from a cut read" do
  around { |example| Dir.mktmpdir { |dir| (@dir = dir) && example.run } }

  let(:runner) { Samagotchi::ToolRunner.new(kernel.tool_host) }
  let(:kernel) { Samagotchi::KernelLoop.new(client: instance_double(Samagotchi::Client), model_name: "test-model") }
  let(:pattern) do
    /\n\[cut: \d+ of \d+ chars; lines (\d+)-(\d+) of (?:\d+-)?\d+ shown; read on with start_line: (\d+)(?:, end_line: (\d+))?\]\z/
  end

  def read(path, cap:, **args)
    runner.run({ name: "read", content: path, **args }, context: run_context(tools: kernel.tool_host.tools), iteration: 1, call_index: 1, call_count: 1,
                                                        on_stream_event: nil, max_tool_output_chars: cap).capped_output
  end

  # The file's lines the reads show whole, the calls followed to the end.
  def follow(path, cap:, **args)
    joined = +""
    loop do
      text = read(path, cap: cap, **args)
      expect(text.length).to be <= cap
      return joined + text.delete_prefix("[read]\n") unless (cut = text.match(pattern))

      expect(cut[3].to_i).to eq(cut[2].to_i + 1)
      joined << text.delete_prefix("[read]\n").lines.first(cut[2].to_i - cut[1].to_i + 1).join
      args = { start_line: cut[3].to_i, end_line: cut[4]&.to_i }.compact
    end
  end

  # A file of random lines: empty ones, non-ASCII, "\n" and "\r\n", with or
  # without a final newline, some that read like chi's own notes.
  def random_file(rng)
    words = ["a", "é", "漢字", "🙂", " ", "\t", "word ", "[cut: 5 of 9 chars; read it in parts]",
             "[read: end_line 9 exceeds 4 lines; returning lines 1-4]"]
    eol = ["\n", "\r\n"].sample(random: rng)
    text = Array.new(rng.rand(40..150)) { Array.new(rng.rand(0..12)) { words.sample(random: rng) }.join + eol }.join
    text = text.delete_suffix(eol) if rng.rand(2).zero?
    File.join(@dir, "f.txt").tap { |path| File.binwrite(path, text) }
  end

  it "joins to the whole file, a range and the rest of the file, nothing missing or repeated" do
    rng = Random.new(20_261_224)
    8.times do
      path = random_file(rng)
      lines = File.readlines(path)
      first = rng.rand(1..lines.size)
      last = rng.rand(first..lines.size)
      expect(follow(path, cap: 800)).to eq(lines.join)
      expect(follow(path, cap: 800, start_line: first)).to eq(lines[(first - 1)..].join)
      expect(follow(path, cap: 800, start_line: first, end_line: last)).to eq(lines[(first - 1)..(last - 1)].join)
    end
  end

  it "doesn't count the note of an end_line past the file, and reads on to the end of the file" do
    path = File.join(@dir, "f.txt")
    File.write(path, (1..200).map { |i| "row #{i}\n" }.join)
    text = read(path, cap: 800, start_line: 11, end_line: 900)

    expect(text).to match(/; lines 11-(\d+) of 200 shown; read on with start_line: \d+\]\z/)
    expect(text[/lines .*/]).to eq(read(path, cap: 800, start_line: 11)[/lines .*/])
  end

  it "keeps today's line for a line longer than the cap, a preview of a big file and a plugin's plain text" do
    path = File.join(@dir, "f.txt")
    File.write(path, "#{"x" * 2000}\nb\n")
    expect(read(path, cap: 800)).to end_with(" chars; read it in parts]")
    File.write(path, "row\n" * 30_000)
    expect(read(path, cap: 800)).to end_with(" chars; read it in parts]")
    allow(Samagotchi::Tools::Read).to receive(:call).and_return("row\n" * 3000)
    expect(read(path, cap: 800)).to end_with(" chars; read it in parts]")
  end

  it "keeps today's line when a plugin changed the read's text in place: its lines aren't the file's" do
    path = File.join(@dir, "f.txt")
    File.write(path, "row\n" * 3000)
    allow(Samagotchi::Tools::Read).to(receive(:call).and_wrap_original { |original, *args, **kw| original.call(*args, **kw).prepend("note\n") })

    text = read(path, cap: 800)
    expect(text).to start_with("[read]\nnote\nrow\n")
    expect(text).to end_with(" chars; read it in parts]")
  end

  it "names the end_line too when a start_line alone is an error" do
    path = File.join(@dir, "f.txt")
    File.write(path, "row\n" * 900)
    with_env("SAMAGOTCHI_READ_END_OPTIONAL" => "false") do
      expect(follow(path, cap: 800)).to eq(File.read(path))
    end
  end
end
