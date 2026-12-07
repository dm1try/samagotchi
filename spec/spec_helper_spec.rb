# frozen_string_literal: true

# The suite's own isolation from the developer's shell and files.
RSpec.describe "spec_helper" do
  it "starts the suite without the shell's log settings" do
    expect(ENV.keys & %w[SAMAGOTCHI_LOG_FILE SAMAGOTCHI_LOG_LEVEL SAMAGOTCHI_LOG_DISABLE]).to eq([])
  end

  it "keeps config and state in temp dirs" do
    expect(ENV["XDG_CONFIG_HOME"]).to eq(SPEC_XDG_CONFIG_HOME)
    expect(ENV["XDG_STATE_HOME"]).to eq(SPEC_XDG_STATE_HOME)
  end

  describe "the leftover-thread report (SpecThreadLeftovers)" do
    it "appends one line for the threads an example left, keyed as the snapshot keys them, and nothing when none" do
      log = File.join(Dir.mktmpdir("leftovers"), "thread_leftovers.log")
      allow(SpecThreadLeftovers).to receive(:path).and_return(log)
      gate = Queue.new
      before = Thread.list
      SpecThreadLeftovers.report("./spec/a_spec.rb:1", before)
      expect(File).not_to exist(log)

      raw = Thread.new { SpecWaiting.pop!(gate, "the example's go", timeout: 30) }
      site = Samagotchi::BackgroundThread.group_key(raw)
      marked = Array.new(2) { |n| Samagotchi::BackgroundThread.start("spec-left:#{n}", area: :worker, kind: :one_shot) { SpecWaiting.pop!(gate, "the go", timeout: 30) } }
      SpecThreadLeftovers.report("./spec/a_spec.rb:2", before)

      expect(File.read(log)).to eq("./spec/a_spec.rb:2\tspec-left x2, #{site} x1\n")
      expect(site).to start_with("spec_helper_spec.rb:")
    ensure
      3.times { gate << :go }
      [raw, *marked].compact.each { |thread| join!(thread, "a left thread") }
      FileUtils.rm_rf(File.dirname(log)) if log
    end

    it "leaves out Ruby's and the gems' own threads and Process::Waiter, never a marked one" do
      waiter = Process.detach(Process.spawn("true"))
      gem_thread = Thread.new { :lazy }
      join!(gem_thread, "the stand-in gem thread")
      allow(gem_thread).to receive(:inspect).and_return("#<Thread:0x01 #{File.join(RbConfig::CONFIG["rubylibdir"], "timeout.rb")}:87 run>")

      expect(SpecThreadLeftovers.noise?(waiter)).to be(true)
      expect(SpecThreadLeftovers.noise?(gem_thread)).to be(true)
      expect(SpecThreadLeftovers.noise?(Thread.current)).to be(false)
    ensure
      join!(waiter, "the detached true") if waiter
    end

    it "never fails the example when it can't write" do
      allow(SpecThreadLeftovers).to receive(:path).and_return("/dev/null/no/such/thread_leftovers.log")
      gate = Queue.new
      thread = Thread.new { SpecWaiting.pop!(gate, "the example's go", timeout: 30) }

      expect { SpecThreadLeftovers.report("./spec/a_spec.rb:3", Thread.list - [thread]) }.to output(/not recorded/).to_stderr
    ensure
      gate << :go
      join!(thread, "the left thread") if thread
    end
  end
end
