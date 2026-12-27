# frozen_string_literal: true

require "net/http"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "support/fake_provider_server"

# The suite's own isolation from the developer's shell and files.
RSpec.describe "spec_helper" do
  it "starts the suite without the shell's log settings" do
    expect(ENV.keys & %w[SAMAGOTCHI_LOG_FILE SAMAGOTCHI_LOG_LEVEL SAMAGOTCHI_LOG_DISABLE]).to eq([])
  end

  it "keeps config and state in temp dirs" do
    expect(ENV["XDG_CONFIG_HOME"]).to eq(SPEC_XDG_CONFIG_HOME)
    expect(ENV["XDG_STATE_HOME"]).to eq(SPEC_XDG_STATE_HOME)
  end

  describe "the real servers' ports (SpecRealPorts)" do
    around { |example| FakeProviderServer.without_webmock { example.run } }

    { "a raw TCPSocket" => ->(port) { TCPSocket.new("127.0.0.1", port) },
      "Socket.tcp" => ->(port) { Socket.tcp("localhost", port) },
      "Net::HTTP" => ->(port) { Net::HTTP.get_response("127.0.0.1", "/", port) } }.each do |name, connect|
      it "refuses #{name}, and notes the example by name for the around hook to fail" do |example|
        SpecRealPorts::PORTS.each do |port|
          expect { connect.call(port) }.to raise_error(Errno::ECONNREFUSED)
          expect(SpecRealPorts.take).to start_with("#{example.location} (#{example.full_description}) connected to port #{port}, ")
        end
        expect(SpecRealPorts.take).to be_nil
      end
    end

    it "notes a fork's connect, rescued there" do
      Process.wait(fork do
        TCPSocket.new("127.0.0.1", 4567)
      rescue SystemCallError
        exit!(0)
      end)

      expect(SpecRealPorts.take).to include("connected to port 4567")
    end

    it "leaves a spec's own server on a free port alone" do
      server = TCPServer.new("127.0.0.1", 0)
      TCPSocket.new("127.0.0.1", server.local_address.ip_port).close
      Socket.tcp("127.0.0.1", server.local_address.ip_port, &:close)

      expect(SpecRealPorts.take).to be_nil
    ensure
      server&.close
    end
  end

  describe "the fired hook events' values (SpecHookValues)" do
    it "fails the example that fired a wrong value, also where the fire site rescues what a hook raises" do
      Dir.mktmpdir("hook-values") do |tmp|
        spec = File.join(tmp, "fires_spec.rb")
        File.write(spec, <<~RUBY)
          require "spec_helper"
          require "samagotchi/hooks"
          RSpec.describe "fires" do
            let(:hooks) { Samagotchi::Hooks::Registry.new }

            it("a wrong word") do
              hooks.fire(:after_turn, { type: :after_turn, status: "ok" })
            rescue StandardError
              nil
            end
            it("a wrong kind, one by one") { hooks.fire_each(:after_generation, { response: 1 }) { nil } }
            it("right values") { hooks.fire(:after_turn, { status: "completed" }) }
            it("its own failure") do
              hooks.fire(:after_turn, { status: "ok" })
              raise "mine"
            end
            it("a value a hook changed") do
              hooks.register(:after_turn) { |event| event[:status] = 1 }
              hooks.fire(:after_turn, { status: "completed" })
            end
          end
        RUBY
        # Its own leftover-thread log, and no part of a recording run.
        env = { "TEST_ENV_NUMBER" => "-hook-values", "SPEC_MAP_DIR" => nil }
        out, = Open3.capture2e(env, RbConfig.ruby, "-S", "rspec", "--options", File::NULL, "-I", __dir__, "--no-color", "--order", "defined", spec,
                               chdir: File.expand_path("..", __dir__))

        expect(out).to include("5 examples, 3 failures")
        expect(out).to include('after_turn\'s status: is "completed" or "canceled", not "ok"', "after_generation's response: is String, not 1")
        expect(out.scan("after_turn's status:").size).to eq(1)
        expect(out.scan(/^rspec \S+ # (.+)$/).flatten).to eq(["fires a wrong word", "fires a wrong kind, one by one", "fires its own failure"])
      end
    end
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
