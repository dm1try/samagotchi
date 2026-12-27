# frozen_string_literal: true

require "spec_helper"
require "samagotchi/bundle_command/page_calls"

# What a page script calls of the page API, read from its source.
RSpec.describe Samagotchi::BundleCommand::PageCalls do
  version = Samagotchi::VERSION

  def findings(source) = described_class.new(source).findings.map { |f| [f.line, f.message, f.fix] }
  def names(source) = described_class.new(source).names

  it "finds each wrong call and keyword: a word of its own, ui, runtime, what a read returns, and a local that holds one" do
    source = <<~RUBY
      days = param "days", %w[7 14], default: "7"
      list = runtime.schedules
      found = runtime.sessions(project: :all, day: 7)
      page "X" do |ui|
        ui.tabel [], columns: {}
        ui.table [], columns: {}, formats: {}
        runtime.schedules.row
        list.wrning
        found.project.nme
        runtime.gard_blocks
      end
    RUBY
    expect(findings(source)).to eq([
      [1, "param takes no default: in chi #{version}", "it takes label:"],
      [3, "runtime.sessions takes no day: in chi #{version}", "did you mean days:? it takes project:, days:"],
      [5, "ui.tabel isn't in chi #{version}'s page API", "did you mean ui.table? docs/pages.md has the API"],
      [6, "ui.table takes no formats: in chi #{version}", "did you mean format:? it takes columns:, format:, key:, total:"],
      [7, "runtime.schedules.row isn't in chi #{version}'s page API", "did you mean runtime.schedules.rows? docs/pages.md has the API"],
      [8, "list.wrning isn't in chi #{version}'s page API", "did you mean list.warning? docs/pages.md has the API"],
      [9, "found.project.nme isn't in chi #{version}'s page API", "did you mean found.project.name? docs/pages.md has the API"],
      [10, "runtime.gard_blocks isn't in chi #{version}'s page API", "did you mean runtime.guard_blocks? docs/pages.md has the API"]
    ])
  end

  it "takes the API's whole surface, Ruby's own methods on it, and a script's own methods" do
    expect(findings(<<~RUBY)).to eq([])
      def money(value) = value.round(2)
      days = param "days", { "7" => "7 days" }, label: "Period"
      page "X" do |ui|
        found = runtime.sessions(project: runtime.launch_dir, days: days.to_i)
        ui.text found.sessions.first.turns.first.anything.to_s
        ui.table runtime.schedules.map(&:row), columns: [:name], format: {}, key: nil, total: nil
        ui.walk title: "t", actors: [], steps: []
        ui.then { |it| money(it.whatever) }
        ui.text runtime.settings.fetch("x").to_s + runtime.data_dir.to_s
      end
    RUBY
  end

  it "takes a name for the API only where it stands for it: another block's, a method's, one written twice or later" do
    expect(findings(<<~RUBY)).to eq([])
      list = runtime.schedules
      [[1]].each { |list| list.nope }
      def show(list, ui) = ui.nope(list.nope)
      ->(list) { list.nope }
      page("X") { |ui| [1].each { |ui| ui.nope } }
      twice = runtime.sessions
      twice = twice.sessions
      twice.nope
      either = runtime.sessions
      either ||= []
      either.nope
      both, = runtime.sessions
      both.nope
      a = b = runtime
      a.nope
    RUBY
  end

  it "isn't caught in a circle by a local whose value names itself or a later local" do
    expect(findings("found = found.sessions\nfound.nope\na = b.x\nb = a.y\na.nope\nb.nope\n")).to eq([])
  end

  it "leaves runtime, page or param when the script defines a method of that name" do
    expect(findings("def runtime = Clock.new\nruntime.nope\n")).to eq([])
  end

  it "leaves what the script guards with respond_to? (a newer chi's), in the findings and the names" do
    expect(findings("runtime.turnz if runtime.respond_to?(:turnz)\n")).to eq([])
    expect(names("runtime.guard_blocks if runtime.respond_to?(:guard_blocks)\n")).to eq(["page.runtime", "page.runtime.respond_to?"])
  end

  it "names each call and keyword from the page, through a local too, once" do
    expect(names(<<~RUBY)).to eq(["page.param", "page.param(label:)", "page.runtime", "page.runtime.sessions", "page.runtime.sessions(days:)",
      days = param "days", %w[7], label: "Period"
      found = runtime.sessions(days: 7)
      page("X") { |ui| ui.text found.days.to_s }
      runtime.sessions(days: 14)
    RUBY
                                  "page.page", "page.ui.text", "page.runtime.sessions.days"])
  end

  it "says nothing about a script that doesn't parse" do
    expect(findings("page 'X' do |ui|\n  ui.nope(\n")).to eq([])
    expect(names("page 'X' do |ui|\n  ui.nope(\n")).to eq([])
  end

  it "knows a page that asks for text of the sessions: a read that always gives it, or include_text: with anything but false" do
    text = ["runtime.follow_ups", "runtime.turn_excerpts([])", "runtime.turns(include_text: true) { nil }", "runtime.turns(:include_text => cases) { nil }",
            "runtime.guard_blocks(days: 7, include_text: show == 'cases')", "include_text = 1\nruntime.turns(include_text:) { nil }", "runtime.turns(**options) { nil }",
            "chi = runtime\nchi.follow_ups", "def read = runtime.follow_ups(days: 7)", "runtime.follow_ups if runtime.respond_to?(:follow_ups)"]
    none = ["runtime.turns { nil }", "runtime.turns(days: 7, include_text: false) { nil }", "runtime.guard_blocks", "runtime.sessions(days: 7)",
            "# runtime.follow_ups", "other.follow_ups", "def follow_ups = 1\nfollow_ups", "page 'x' do |ui|"]
    expect(text.reject { |source| described_class.new(source).reads_text? }).to eq([])
    expect(none.select { |source| described_class.new(source).reads_text? }).to eq([])
  end

  it "finds nothing in the pages docs/pages.md shows" do
    examples = File.read(File.expand_path("../../../docs/pages.md", __dir__))
                   .scan(/^```ruby\n(.*?)^```/m).map { |(source)| source.gsub(/^ *\.\.\.$/, "") }
    expect(examples.flat_map { |source| names(source) }).to include("page.param", "page.ui.table(columns:)")
    examples.each { |source| expect(findings(source)).to eq([]), source }
  end

  # The one list written by hand: each key is a member of its class, and what it names loads.
  it "has in MEMBERS only members that exist" do
    described_class::MEMBERS.each do |owner, members|
      klass = described_class.class_named(owner)
      members.each do |member, returned|
        expect(klass.public_method_defined?(member.to_s.delete_suffix("[]").delete_suffix("{}"))).to be(true), "#{owner} #{member}"
        expect(described_class.class_named(returned)).to be_a(Class)
      end
    end
  end
end
