# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "stringio"
require "tmpdir"
require "yaml"
require "samagotchi/bundle_command"

# The user-facing bundle diff, using an invented Markdown file: three
# separate clashes under Steps, one under Gotchas, and two additions in
# different places that git can merge without a clash.
RSpec.describe "chi bundle diff" do
  let(:root) { Dir.mktmpdir("chi-bundle-diff-") }
  let(:source) { File.join(root, "source") }
  let(:current_path) { File.join(Samagotchi::MemoryPaths.system_dir, "notes.md") }
  let(:base) do
    <<~MD
      # Guide

      ## Steps
      - base one
      keep 1
      keep 2
      keep 3
      keep 4
      keep 5
      keep 6
      - base two
      keep 7
      keep 8
      keep 9
      keep 10
      keep 11
      keep 12
      - base three
      keep 13
      keep 14
      keep 15
      keep 16
      keep 17
      keep 18
      - base four

      ## Gotchas
      - base gotcha

      ## Notes
      base note

      ## End
      end
    MD
  end
  let(:ours) do
    base.sub("- base one\n", "- mine one\n")
         .sub("- base two\n", "- mine two\n")
         .sub("- base three\n", "- mine three\n")
         .sub("- base gotcha\n", "- mine gotcha\n")
         .sub("base note\n", "base note\nuser addition\n")
  end
  let(:theirs) do
    base.sub("- base one\n", "- bundle one\n")
         .sub("- base two\n", "- bundle two\n")
         .sub("- base three\n", "- bundle three\n")
         .sub("- base gotcha\n", "- bundle gotcha\n")
         .sub("end\n", "end\nbundle addition\n")
  end

  around do |example|
    with_env("XDG_CONFIG_HOME" => File.join(root, "config"), "XDG_STATE_HOME" => File.join(root, "state")) { example.run }
  end

  after { FileUtils.rm_rf(root) }

  def chi(*args, out: StringIO.new)
    err = StringIO.new
    code = Samagotchi::BundleCommand.new(args, stdin: StringIO.new(""), stdout: out, stderr: err).run
    [out.string, err.string, code]
  end

  def write_bundle(version, content)
    FileUtils.mkdir_p(source)
    File.write(File.join(source, "notes.md"), content)
    File.write(File.join(source, "manifest.yml"), YAML.dump(
      "name" => "demo", "version" => version, "scope" => "system",
      "files" => { "notes.md" => "sha256:#{Digest::SHA256.hexdigest(content)}" }
    ))
  end

  before do
    write_bundle("1.0.0", base)
    expect(chi("install", source).last).to eq(0)
    File.write(current_path, ours)
    write_bundle("2.0.0", theirs)
    expect(chi("upgrade", source, "--no-agent").last).to eq(2)
  end

  it "shows your changes, the new version's changes, and each clash heading" do
    out, err, code = chi("diff", "demo", "notes.md")

    expect([err, code]).to eq(["", 0])
    expect(out).to include("Your changes", "What the new version changes (2.0.0)", "Both changed")
    expect(out).to include("## Steps", "## Gotchas", "Steps: 3 places", "Gotchas: 1 place")
    expect(out).to include("+user addition", "+bundle addition")
    expect(out).not_to include("--- base")
  end

  it "keeps the whole texts with --full" do
    out, err, code = chi("diff", "demo", "notes.md", "--full")

    expect([err, code]).to eq(["", 0])
    expect(out).to include(base, ours, theirs)
  end

  it "gives the agent real three-way diffs and the full-file paths" do
    info = conflict_info
    prompt = conflict_prompt(info)

    expect(prompt).to include("Your changes:", "What the new version changes (2.0.0):")
    expect(prompt).to include("-- base one", "+- mine one", "+- bundle one")
    expect(prompt).to include("+user addition", "+bundle addition")
    expect(prompt).to include("old text: #{info[:base]}", "your file: #{info[:current]}", "incoming: #{info[:incoming]}")
    expect(prompt).not_to include("current vs incoming preview")
  end

  it "caps the agent's diff at 200 lines and points to the full files" do
    info = conflict_info
    File.write(info[:base], (1..300).map { |i| "old #{i}\n" }.join)
    File.write(info[:current], (1..300).map { |i| "mine #{i}\n" }.join)
    File.write(info[:incoming], (1..300).map { |i| "bundle #{i}\n" }.join)

    prompt = conflict_prompt(info)

    expect(prompt).to include("more lines", "cut at 200 lines", "the full files are at the three paths above")
  end

  it "reports missing old and current files as plain sentences and keeps exit zero" do
    info = conflict_info
    FileUtils.rm_f(info[:base])
    FileUtils.rm_f(info[:current])

    out, err, code = chi("diff", "demo", "notes.md")

    expect([err, code]).to eq(["", 0])
    expect(out).to include("no saved old text (an older install).", "the file on disk is missing.")
  end

  it "shows your file when the old text is missing" do
    info = conflict_info
    FileUtils.rm_f(info[:base])

    out, err, code = chi("diff", "demo", "notes.md")

    expect([err, code]).to eq(["", 0])
    expect(out).to include("no saved old text (an older install).", "--- Your file (on-disk) ---", "user addition")
  end

  it "says when there are no changes of yours" do
    File.write(current_path, base)

    out, = chi("diff", "demo", "notes.md")

    expect(out).to include("no changes of yours")
  end

  it "says when the three texts have no clashes" do
    info = conflict_info
    File.write(info[:current], theirs)

    out, = chi("diff", "demo", "notes.md")

    expect(out).to include("Both changed:\nno clashes")
  end

  it "does not cut the command's diffs" do
    info = conflict_info
    File.write(info[:base], (1..300).map { |i| "old #{i}\n" }.join)
    File.write(info[:current], (1..300).map { |i| "mine #{i}\n" }.join)
    File.write(info[:incoming], (1..300).map { |i| "bundle #{i}\n" }.join)

    out, err, code = chi("diff", "demo", "notes.md")

    expect([err, code]).to eq(["", 0])
    expect(out).to include("mine 300", "bundle 300")
    expect(out).not_to include("more lines")
  end

  it "shows only your additions after a finished merge" do
    info = conflict_info
    File.write(info[:current], theirs.sub("end\n", "end\nuser addition\n"))
    Samagotchi::MemoryBundle::Provenance.new(name: "demo").resolve_conflicts({ "notes.md" => info })

    out, = chi("diff", "demo", "notes.md")

    expect(out).to include("+user addition")
    expect(out).not_to include("What the new version changes", "Both changed", "+bundle one")
  end

  it "keeps CRLF and non-English Markdown readable" do
    info = conflict_info
    File.write(info[:base], "## Шаги\r\nold\r\n")
    File.write(info[:current], "## Шаги\r\nmine\r\n")
    File.write(info[:incoming], "## Шаги\r\nbundle\r\n")

    out, err, code = chi("diff", "demo", "notes.md")

    expect([err, code]).to eq(["", 0])
    expect(out).to be_valid_encoding
    expect(out).to include("## Шаги", "-old", "+mine", "+bundle")
  end

  it "colours only a colour terminal and never with NO_COLOR" do
    tty = -> { Class.new(StringIO) { def tty? = true }.new }
    with_env("TERM" => "xterm", "NO_COLOR" => nil) do
      out, = chi("diff", "demo", "notes.md", out: tty.call)
      expect(out).to include("\e[32m", "\e[31m")
    end
    with_env("TERM" => "xterm", "NO_COLOR" => "1") do
      out, = chi("diff", "demo", "notes.md", out: tty.call)
      expect(out).not_to include("\e[")
    end
    out, = chi("diff", "demo", "notes.md")
    expect(out).not_to include("\e[")
  end

  it "keeps the last character of an unterminated line in colour" do
    tty = Class.new(StringIO) { def tty? = true }.new
    with_env("TERM" => "xterm", "NO_COLOR" => nil) do
      diff = Samagotchi::BundleCommand::Diff.new(stdout: tty)

      expect(diff.send(:paint, "+LASTLIN")).to eq("\e[32m+LASTLIN\e[0m")
    end
  end

  def conflict_info
    prov = Samagotchi::MemoryBundle::Provenance.new(name: "demo")
    { base: prov.base_path("notes.md"), current: current_path, incoming: prov.incoming_path("notes.md") }
  end

  def conflict_prompt(info)
    command = Samagotchi::BundleCommand.new([], stdin: StringIO.new, stdout: StringIO.new, stderr: StringIO.new)
    command.send(:build_conflict_prompt, "demo", { "notes.md" => info }, source)
  end
end
