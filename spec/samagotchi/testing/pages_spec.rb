# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "tmpdir"
require "samagotchi/testing"

# Samagotchi::Testing::Pages: a bundle's page, installed and run (a real
# runner process) in the sandbox.
RSpec.describe Samagotchi::Testing::Pages do
  let(:dir) { File.join(Dir.mktmpdir("kit-pages-"), "report") }
  let(:script) do
    <<~RUBY
      days = param "days", { "7" => "7 days", "14" => "14 days" }, label: "Period"
      page "Report" do |ui|
        ui.text "\#{days} days, \#{runtime.settings["word"]}, from \#{runtime.launch_dir.inspect}"
        ui.text File.read(File.join(runtime.data_dir, "notes.txt"))
      end
    RUBY
  end

  after { FileUtils.rm_rf(File.dirname(dir)) }

  # A bundle with one page of that script; +sha+ replaces the recorded one.
  def bundle(script, sha: Digest::SHA256.hexdigest(script))
    FileUtils.mkdir_p(File.join(dir, "scripts"))
    File.write(File.join(dir, "scripts", "report.rb"), script)
    File.write(File.join(dir, "manifest.yml"), <<~YAML)
      name: report
      version: 0.1.0
      settings: [word]
      scripts:
        report.rb: sha256:#{sha}
      pages: [report.rb]
    YAML
  end

  def write_notes(sandbox, text)
    FileUtils.mkdir_p(sandbox.data_dir("report"))
    File.write(File.join(sandbox.data_dir("report"), "notes.txt"), text)
  end

  it "runs the page with params and a launch folder, over the sandbox's settings and data" do
    bundle(script)
    Samagotchi::Testing::Sandbox.with do |sandbox|
      sandbox.config("bundles" => { "report" => { "word" => "hello" } })
      write_notes(sandbox, "a note")

      run = described_class.run(dir, "report", params: { days: 14 }, launch_dir: sandbox.work_dir)

      expect(run).to have_attributes(ok?: true, error: nil, title: "Report", stderr: "")
      expect(run.blocks.map { |block| block["text"] }).to eq(["14 days, hello, from #{sandbox.work_dir.inspect}", "a note"])
      expect(run.lines).to include("params: days=14 (7, 14)", "== block 2: text", "a note")
      expect(JSON.parse(run.json)).to include("name" => "report", "blocks" => run.blocks)
      expect(described_class.run(dir, "report").blocks.first["text"]).to eq("7 days, hello, from nil")
    end
  end

  it "answers a failed run with its error, and keeps the last good blocks" do
    bundle(script)
    Samagotchi::Testing::Sandbox.with do |sandbox|
      write_notes(sandbox, "a note")
      good = described_class.run(dir, "report")
      expect(described_class.run(dir, "report", params: { days: 3 })).to have_attributes(ok?: false, error: /days/, blocks: good.blocks)

      bundle("warn 'on its way'\nraise 'boom'\n") # the folder as it is now
      failed = described_class.run(dir, "report")
      expect(failed).to have_attributes(ok?: false, error: /boom/, stderr: /on its way/, blocks: good.blocks)
      expect(failed.lines).to include(/\Aerror: line 2: .*boom/, "  on its way")
    end
  end

  it "lists the bundle's pages, and whether they ran" do
    bundle(script)
    Samagotchi::Testing::Sandbox.with do |sandbox|
      expect(described_class.list(dir).map(&:to_h)).to eq([{ name: "report", bundle: "report", state: :never_ran }])
      write_notes(sandbox, "a note")
      described_class.run(dir, "report")
      expect(described_class.list(dir).map(&:state)).to eq([:ok])
    end
  end

  it "raises on a page the bundle doesn't have, and with no sandbox makes one and leaves it" do
    bundle(script)
    expect { described_class.run(dir, "other") }.to raise_error(Samagotchi::Pages::Missing, "no page other")
    expect(Samagotchi::Testing::Sandbox.current).to be_nil
  end

  # An edit before `chi bundle check --fix`: the test runs the edited script.
  it "runs a script whose manifest line is out of date" do
    bundle('page("Report") { |ui| ui.text "edited" }', sha: "0" * 64)
    expect(described_class.run(dir, "report")).to have_attributes(ok?: true, blocks: [{ "type" => "text", "text" => "edited" }])
  end
end
