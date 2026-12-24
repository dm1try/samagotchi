# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/tool_names"
require "samagotchi/tool_activity"
require "samagotchi/tool_output_cut"
require "samagotchi/toolkit_report_command"
require "samagotchi/tools/read"
require "samagotchi/tools/execute"

# Tool outputs are stored in the session's messages and read back by their
# words: ToolActivity (a row's status, a replay's) and chi web's read view
# (read_view.js) and inline output (turn_html.js) match prefixes, since an
# output is model-facing text with no code beside it (docs/architecture.md,
# "Codes beside words"). These pin each prefix a reader relies on against the
# Ruby that writes it, so a reword fails here rather than silently turning
# saved rows into something else.
# The tool_runner.rb source lines are matched as written, "#{…}" included.
# rubocop:disable-next Lint/InterpolationCheck
RSpec.describe "tool-output prefixes the readers rely on" do
  let(:public_dir) { File.expand_path("../lib/samagotchi/web/public", __dir__) }
  let(:read_view) { File.read(File.join(public_dir, "read_view.js")) }
  let(:turn_html) { File.read(File.join(public_dir, "turn_html.js")) }
  # ToolRunner writes the "ran as: …" line (#changed_call_line) and an image's
  # lines (#image_notes) with no constant to pin: its source is.
  let(:tool_runner) { File.read(File.expand_path("../lib/samagotchi/tool_runner.rb", __dir__)) }

  # A JS regex literal `const NAME = /…/;` as a Ruby Regexp (these use no
  # syntax the two read differently).
  def js_regex(source, name)
    Regexp.new(source.match(%r{const #{name} = /(.*?)/;}).captures.fetch(0))
  end

  # A stopped or not-run command's words are in every saved session, and
  # ToolActivity reads them back as "stopped": rewording one turns those
  # rows into errors. Each starts "Error:" for the model.
  it "keeps execute's stop and not-run words, read back as stopped" do
    execute = Samagotchi::ToolNames::Execute
    expect([execute::NOT_RUN_ON_STOP, execute::STOPPED_BY_USER, *execute::NOT_RUN.values, *execute::STOPPED_BY.values]).to eq(
      ["Error: not run, the user stopped the turn", "Error: command stopped by the user",
       "Error: not run, a signal to chi stopped the turn", "Error: not run, the session was stopped",
       "Error: not run, the user stopped the command",
       "Error: command stopped by a signal to chi", "Error: command stopped as the session was stopped"]
    )
    [execute::NOT_RUN_ON_STOP, *execute::NOT_RUN.values].each do |words|
      expect(Samagotchi::ToolActivity.tool_activity_status(words, "execute")).to eq("stopped"), words
    end
    [execute::STOPPED_BY_USER, *execute::STOPPED_BY.values].each do |words|
      expect(Samagotchi::ToolActivity.tool_activity_status("#{words}\nexit: 130", "execute")).to eq("stopped"), words
    end
    expect(Samagotchi::ToolActivity.tool_activity_status("Error: boom", "read")).to eq("error")
  end

  it "keeps read_view.js's leads in step with the saved output's (ToolActivity::SAVED_LEAD, RUN_LEAD, UNFINISHED)" do
    expect(read_view).to include('text.startsWith("ran as: ")', 'text.startsWith("[read]\n")')
    expect(tool_runner).to include('["ran as: #{call[:name]}", params].compact.join(" ")', 'return "[#{call[:name]}]\n#{notes.first}"')
    saved = "ran as: read path=a.rb\n[#{Samagotchi::ToolNames::Read::NAME}]\nline one"

    expect(saved).to start_with("ran as: ")
    expect(saved.sub(/\A[^\n]*\n/, "")).to start_with("[read]\n")
    expect(Samagotchi::ToolActivity::SAVED_LEAD.match(saved).to_s).to eq("ran as: read path=a.rb\n[read]\n")
    expect(Samagotchi::ToolkitReportCommand::RUN_LEAD.match(saved).captures).to eq(["read"])
    expect(Samagotchi::ToolOutputCut::UNFINISHED).to match("ran as: execute command=x\n[execute]\nError: y")
  end

  it "keeps read_view.js's not-the-file checks in step with what Tools::Read writes" do
    expect(read_view).to include('text.startsWith("Error: ")', 'text.startsWith("truncated=true\n")')
    marker = js_regex(read_view, "MARKER")
    image = js_regex(read_view, "IMAGE")

    Dir.mktmpdir do |dir|
      file = File.join(dir, "a.rb")
      File.write(file, "one\ntwo\n")
      clamped = Samagotchi::Tools::Read.call(file, start_line: 1, end_line: 9)
      expect(clamped.lines.last).to match(marker)
      expect(Samagotchi::Tools::Read.call(File.join(dir, "missing.rb"))).to start_with("Error: ")

      big = File.join(dir, "big.txt")
      File.write(big, "x\n" * 5000)
      preview = Samagotchi::Tools::Read.build_truncated_preview(path: big, file_size: File.size(big), preview_bytes: 200)
      expect(preview).to start_with("truncated=true\n")
      expect(preview.lines.map(&:chomp)).to include(match(marker))

      png = File.join(dir, "dot.png")
      File.binwrite(png, ["89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d4944415478da63f8ffff3f0005fe02fea7d6a4d80000000049454e44ae426082"].pack("H*"))
      expect(Samagotchi::Tools::Read.call(png)).to match(image)
    end
    # The lines ToolRunner writes instead of an image it can't attach.
    expect(tool_runner).to include('notes << "#{description} is an image; #{reason}"',
                                   'notes << "#{description} is not attached: at most')
    expect(image).to match("a.png (1×1 PNG) is an image; the model reads no images")
    expect(image).to match("a.png (PNG) is not attached: at most 8 images per tool result")
    expect(Samagotchi::ToolOutputCut.head_line(10, 20).lstrip).to match(marker)
    lines = Samagotchi::Tools::Read::TextResult::Lines.new(first: 1, last: 9, end_line: nil)
    expect(Samagotchi::ToolOutputCut.read_line(10, 20, lines, 3).lstrip).to match(marker)
  end

  it "keeps turn_html.js's execute labels in step with what Tools::Execute writes and ToolOutputCut reads" do
    expect(turn_html).to include('"\nstderr:\n"', 'shown.startsWith("stdout:\n")')
    both = Dir.mktmpdir { |dir| Samagotchi::Tools::Execute.call("echo out; echo err >&2", cwd: dir) }

    expect(both).to start_with("stdout:\n")
    expect(both).to include("\nstderr:\n")
    expect("\n#{both}").to include(Samagotchi::ToolOutputCut::STDOUT_LABEL, Samagotchi::ToolOutputCut::STDERR_LABEL)
  end
end
