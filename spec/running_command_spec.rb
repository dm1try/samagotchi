# frozen_string_literal: true

require "spec_helper"
require "samagotchi/running_command"
require "samagotchi/session_command_catalog"

# /running's text. The rows' words: spec/running_now/words_spec.rb.
RSpec.describe Samagotchi::RunningCommand do
  let(:list) { { jobs: [], services: [], other_threads: [] } }
  let(:running_now) { instance_double(Samagotchi::RunningNow, list: list) }

  def run(args = "", running: -> { running_now }, yours: true) = described_class.new(running: running).run(args, yours: yours)

  def row(label, detail, elapsed_ms, parent: nil, pid: nil, id: "x:1")
    { id: id, parent: parent, label: label, detail: detail, elapsed_ms: elapsed_ms, pid: pid }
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

  it "needs a worker, and takes only a stop with a pid" do
    expect(run(running: -> {})).to eq(["/running works in a session with a worker", :error])
    expect(run(" stop 7", running: -> {})).to eq(["/running works in a session with a worker", :error])
    [" x", "stop", "stop x", "stop 0", "stop -7", "stop 7 8"].each { |args| expect(run(args)).to eq(["usage: /running [stop PID]", :error]) }
  end

  describe "stop PID" do
    before do
      list[:jobs] = [row("Turn: hi", "", 1000, id: "turn:t-1"), row("bundle install", "task, started by you", 150_000, pid: 48_377, id: "task:a"),
                     row("npm run dev", "task, started by the model", 1000, pid: 4837, id: "task:b")]
    end

    def stopping(outcome, error: nil)
      allow(running_now).to receive(:stop).and_return(Samagotchi::RunningNow::StopResult.new(outcome: outcome, error: error))
      run(" stop 48377")
    end

    it "stops the task the list prints with that pid, by its row's id" do
      expect(stopping(:requested)).to eq(["Stopped: bundle install", :ok])
      expect(running_now).to have_received(:stop).once.with("task:a")
    end

    it "says why when it didn't" do
      expect(stopping(:not_running)).to eq(["It has already ended.", :ok])
      expect(stopping(:failed, error: "Error: no")).to eq(["Not stopped: Error: no", :error])
      expect(stopping(:not_stoppable)).to eq(["Not stopped: chi can't tell if that process is still this task", :error])
    end

    it "stops nothing for a pid the list doesn't have" do
      expect(running_now).not_to receive(:stop)
      expect(run("stop 48213")).to eq(["No background task with pid 48213.", :error])
    end

    it "is only the user's own to type: an agent's line stops nothing" do
      expect(running_now).not_to receive(:stop)
      expect(run("stop 48377", yours: false)).to eq(["Only you can stop it: type it yourself.", :error])
      expect(run(yours: false).last).to eq(:ok)
    end
  end
end
