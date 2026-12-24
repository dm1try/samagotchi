# frozen_string_literal: true

require "fileutils"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "../../script/release/release_steps"

# How `rake release:check` runs its commands, with tiny made-up ones.
RSpec.describe ReleaseSteps do
  let(:out) { StringIO.new }
  let(:tmp) { Dir.mktmpdir("release-steps-") }

  after { FileUtils.rm_rf(tmp) }

  def sh(script) = ["sh", "-c", script]

  def together(commands) = described_class.run_together!(commands, out: out)

  describe ".run_together!" do
    it "prints each command's output whole, stderr too, under its name and with its time" do
      # Each waits for the other's first line, so they do run at the same time.
      meet = ->(mine, other) { "echo #{mine} 1; touch #{tmp}/#{mine}; until [ -e #{tmp}/#{other} ]; do sleep 0.01; done; echo #{mine} 2 >&2" }
      together("one" => sh(meet.call("a", "b")), "two" => sh(meet.call("b", "a")))

      expect(out.string).to match(/^== one\na 1\na 2\none: OK, \d+\.\d s$/)
      expect(out.string).to match(/^== two\nb 1\nb 2\ntwo: OK, \d+\.\d s$/)
    end

    it "lets the others finish when one fails, then names it" do
      slow = "until [ -e #{tmp}/failed ]; do sleep 0.01; done; sleep 0.2; echo slow done"
      expect { together("bad" => sh("echo why; touch #{tmp}/failed; exit 3"), "slow" => sh(slow)) }
        .to raise_error(ReleaseSteps::Error, "bad: failed (exit 3)")
      expect(out.string).to match(/^== bad\nwhy\nbad: failed \(exit 3\), /)
      expect(out.string).to match(/^== slow\nslow done\nslow: OK, /)
    end

    it "names every one that failed, a killed one too" do
      expect { together("a" => sh("exit 1"), "ok" => sh("exit 0"), "b" => sh("kill -KILL $$")) }
        .to raise_error(ReleaseSteps::Error) { |e| expect(e.message.split("\n  ")).to contain_exactly("a: failed (exit 1)", "b: failed (signal 9)") }
    end

    it "fails for a command that can't start and still runs the others" do
      expect { together("gone" => ["/no/such/command"], "ok" => sh("echo ran")) }
        .to raise_error(ReleaseSteps::Error, /\Agone: can't start: No such file/)
      expect(out.string).to match(/^== ok\nran\nok: OK, /)
    end
  end

  describe ".run!" do
    it "passes, or fails with the command's name" do
      expect { described_class.run!("rspec", sh("exit 0"), out: out) }.not_to raise_error
      expect { described_class.run!("rspec", sh("exit 2"), out: out) }.to raise_error(ReleaseSteps::Error, "rspec: failed (exit 2)")
    end
  end

  %w[INT TERM].each do |signal|
    it "stops the commands and what they started on #{signal}" do
      pids = File.join(tmp, "pids")
      command = "sleep 60 & echo $$ $! > #{pids}.new; mv #{pids}.new #{pids}; wait"
      helper = File.expand_path("../../script/release/release_steps.rb", __dir__)
      check = Process.spawn(RbConfig.ruby, "-r", helper, "-e", "ReleaseSteps.run_together!({ 'long' => ['sh', '-c', ARGV[0]] })",
                            command, out: File::NULL, err: File::NULL)
      wait_for("the command's pids") { File.exist?(pids) }
      Process.kill(signal, check)
      _, status = Process.wait2(check)

      expect(status).not_to be_success
      started = File.read(pids).split.map(&:to_i)
      expect(started.size).to eq(2)
      expect(started.select { |pid| Samagotchi::ProcessGroup.alive?(pid) }).to eq([])
    end
  end

  it "says how long a step took, also when it failed" do
    described_class.step("fine", out: out) { out.puts "work" }
    expect { described_class.step("broken", out: out) { raise "no" } }.to raise_error("no")
    expect(out.string).to match(/\A\n== fine\nwork\nfine: \d+\.\d s\n\n== broken\nbroken: \d+\.\d s\n\z/)
  end
end
