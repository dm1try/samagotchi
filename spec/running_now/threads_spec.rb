# frozen_string_literal: true

require "spec_helper"
require "samagotchi/background_thread"
require "samagotchi/running_now/threads"

RSpec.describe Samagotchi::RunningNow::Threads do
  let(:gate) { Thread::Queue.new }
  let(:threads) { [] }
  let(:source) { described_class.new(list: -> { threads }) }

  after do
    gate.close
    threads.each { |thread| join!(thread, "a named thread") }
  end

  def start(*names)
    names.each { |name| threads << Samagotchi::BackgroundThread.start(name, area: :worker, kind: :one_shot) { gate.pop } }
  end

  {
    "bridge-accept" => "bridge", "context-poller" => "attached context", "idle_scheduler" => "heartbeat", "relay-watch" => "relay",
    "idle-recap" => "recap", "side-aside" => "judgment", "side-judgment:approval" => "judgment approval",
    "audience:participant" => "audience participant", "private-command" => "private command", "scratch-watch" => "scratch",
    "anytime-command:/btw" => "/btw", "anytime-command" => "command", "prompt-warmup" => "warmup", "toolkit-warmup" => "warmup",
    "model-list:work" => "model list", "model-relist" => "model list", "plugin-init:mcp-2" => "setup", "delegate-wake" => "delegate report",
    "plugin-stop:mcp" => "plugin stop", "plugin-reload-check" => "reload check", "chi-sign-in" => "sign-in",
    "keychain-read" => "keychain", "signal:TERM" => "signal", "something-new:x" => "something-new:x"
  }.each do |name, word|
    it "calls #{name} #{word}" do
      start(name)

      expect(source.names).to eq([word])
    end
  end

  it "sorts them and keeps repeats: how many there are is their number" do
    start("model-list:b", "bridge-accept", "model-list:a", "context-poller")

    expect(source.names).to eq(["attached context", "bridge", "model list", "model list"])
  end

  it "leaves out what has a line of its own, a task's own helpers and the thread that asks" do
    start("plugin-init:mcp-1", "plugin-init:mcp-2", "task_exit_status", "task-stop:20261223101500-1a2b3c4d", "anytime-command:/running",
          "bridge-accept")

    expect(source.names(shown: ["init:mcp-1"], except: threads[4])).to eq(%w[bridge setup])
  end

  it "reads this process's marked threads by default" do
    start("bridge-accept")

    expect(described_class.new.names).to include("bridge")
  end
end
