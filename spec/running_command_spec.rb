# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_command"
require "samagotchi/session_command_catalog"

# /running's text. The rows' words: spec/running_now/words_spec.rb.
RSpec.describe Samagotchi::RunningCommand do
  let(:list) { { jobs: [], services: [], other_threads: [] } }
  let(:running_now) { instance_double(Samagotchi::RunningNow, list: list) }

  def run(args = "", running: -> { running_now }) = described_class.new(running: running).run(args)

  def row(label, detail, elapsed_ms, parent: nil, pid: nil)
    { id: "x:1", parent: parent, label: label, detail: detail, elapsed_ms: elapsed_ms, pid: pid }
  end

  it "is the catalogue's name" do
    expect(Samagotchi::SessionCommandCatalog::RUNNING_COMMAND).to eq(described_class::NAME)
  end

  it "prints a line per job, a step inside its turn, and how many other threads run" do
    list[:jobs] = [row("Turn: Run the tests and fix what fails.", "waits for task npm test", 192_000),
                   row("ruby bench/import.rb", "execute, started by the model", 22_000, parent: "turn:t-1"),
                   row("npm run dev", "task, started by the model", 525_600_000, pid: 31_250)]
    list[:other_threads] = %w[bridge heartbeat title]

    text, status = run

    expect(status).to eq(:ok)
    expect(text.lines.map(&:chomp)).to eq(["  Turn: Run the tests and…         3:12   waits for task npm test",
                                           "    ruby bench/import.rb           0:22   execute, started by the model",
                                           "  npm run dev                   6 d 2 h   task, started by the model, pid 31250",
                                           "",
                                           "  3 other chi threads"])
  end

  it "keeps the columns with a long label, a long time and an unknown one" do
    list[:jobs] = [row("bundle exec rspec spec/web/app_spec.rb", "task, started by the model", 86_340_000),
                   row("task 9c0d1e2f", "task, record unreadable", nil), row("Turn: hi", "", 1000)]

    lines = run.first.lines.map(&:chomp)

    expect(lines).to eq(["  bundle exec rspec spec/w… 23 h 59 min   task, started by the model",
                         "  task 9c0d1e2f                           task, record unreadable",
                         "  Turn: hi                         0:01"])
  end

  it "says nothing is running only when that was read" do
    expect(run).to eq(["Nothing is running.", :ok])
    list[:other_threads] = ["bridge"]
    expect(run).to eq(["Nothing is running.\n\n  1 other chi thread", :ok])
    allow(running_now).to receive(:list).and_raise(Samagotchi::RunningNow::Unreadable)
    expect(run).to eq(["could not read what is running", :error])
  end

  it "prints the services in a part of their own, after the jobs or after nothing" do
    list[:jobs] = [row("npm run build", "task, started by the model", 50_000, pid: 48_377)]
    list[:services] = [row("chrome", "service, started by the mcp bundle", 4_320_000, pid: 47_100)]
    list[:other_threads] = %w[bridge heartbeat]
    services = ["  Services",
                "  chrome                     1 h 12 min   service, started by the mcp bundle, pid 47100",
                "",
                "  2 other chi threads"]

    expect(run.first.lines.map(&:chomp)).to eq(["  npm run build                    0:50   task, started by the model, pid 48377", "", *services])
    list[:jobs] = []
    expect(run.first.lines.map(&:chomp)).to eq(["Nothing is running.", "", *services])
  end

  it "leaves its own thread out" do
    run
    expect(running_now).to have_received(:list).with(except: Thread.current)
  end

  it "needs a worker, and takes no words" do
    expect(run(running: -> {})).to eq(["/running works in a session with a worker", :error])
    expect(run(" x")).to eq(["usage: /running", :error])
  end
end
