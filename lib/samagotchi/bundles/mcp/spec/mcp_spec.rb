# frozen_string_literal: true

require "fileutils"
require "json"
require "rbconfig"
require "samagotchi/testing/rspec"

# What the mcp bundle takes from chi's stable names (docs/plugins.md, "Stable
# for bundles"), through a real session with a small server of its own. The
# rest of the bundle's specs are chi's (spec/samagotchi/plugin/mcp_*_spec.rb).
RSpec.describe "The mcp bundle", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  # Every process a server started, killed after the example if a failure
  # left it (each also ends by itself after 30 s).
  let(:started) { [] }

  after do
    started.each do |pid|
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    end
  end

  # The command of a server that has no tools. It writes its RUBYLIB,
  # its folder and the pids it started to +report+, once it runs. A +stubborn+ one ignores TERM
  # and its stdin's end, and has two children that ignore TERM: one in its
  # process group, one in a group of its own.
  def server(report, stubborn: false)
    script = File.join(sandbox.root, "server.rb")
    File.write(script, <<~'RUBY')
      require "json"
      $stdout.sync = true
      report, stubborn = ARGV
      pids = [Process.pid]
      if stubborn
        trap("TERM") {}
        [{}, { pgroup: true }].each do |group|
          pids << Process.spawn("/bin/sh", "-c", "trap '' TERM; exec sleep 30", in: File::NULL, out: File::NULL, err: File::NULL, **group)
        end
      end
      File.write("#{report}.new", JSON.generate(pids: pids, rubylib: ENV["RUBYLIB"], cwd: Dir.pwd))
      File.rename("#{report}.new", report)
      $stdin.each_line do |line|
        request = JSON.parse(line)
        result = { "initialize" => { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "small", version: "1" } },
                   "tools/list" => { tools: [] } }[request["method"]]
        puts JSON.generate(jsonrpc: "2.0", id: request["id"], result: result) if result
      end
      sleep 30 if stubborn
    RUBY
    [RbConfig.ruby, "--disable-gems", script, report, *("stubborn" if stubborn)]
  end

  # What a server wrote to +report+ once it ran.
  def report_of(report)
    wait_for("the server's report", timeout: 10) { File.file?(report) }
    JSON.parse(File.read(report)).tap { |written| started.concat(written["pids"]) }
  end

  it "says how chi counts a tool's tokens" do
    plugin = load_bundle(bundle_dir).plugin
    estimate = lambda do |chars|
      Samagotchi::Tools::ToolIndex.spec_tokens(Samagotchi::Plugin::Api.tool_spec("t", "d" * chars, schema: { "type" => "object", "properties" => {} }) { nil })
    end

    expect(estimate.call(4_100) - estimate.call(100)).to eq(4_000 / plugin.class::CHARS_PER_TOKEN)
  end

  it "leaves no process of a server that ignores TERM and its stdin's end, nor of what it started" do
    report = File.join(sandbox.root, "stubborn.json")
    session = start_session(bundle_dir, settings: { servers: { stubborn: { command: server(report, stubborn: true) } } })
    session.turn("hi", answers: ["hello"]) # the server's start is over
    pids = report_of(report)["pids"]
    expect(pids.size).to eq(3)
    expect(pids.reject { |pid| process_gone?(pid) }).to eq(pids)

    session.close
    pids.each { |pid| wait_for("process #{pid} to be gone") { process_gone?(pid) } }
  end

  it "starts a server without chi's own Ruby settings, but with the ones its env: gives" do
    ENV["RUBYLIB"] = "/chi/lib"
    reports = %w[plain own].to_h { |name| [name, File.join(sandbox.root, "#{name}.json")] }
    start_session(bundle_dir, settings: { servers: { plain: { command: server(reports["plain"]) },
                                                     own: { command: server(reports["own"]), env: { RUBYLIB: "/server/lib" } } } })

    expect(report_of(reports["plain"])["rubylib"]).to be_nil
    expect(report_of(reports["own"])["rubylib"]).to eq("/server/lib")
  end

  describe "the saved tool list in another folder" do
    # A session's start in +cwd+ with the small server configured: the
    # server's folder when it ran, nil when its saved list was enough.
    def start_in(cwd, **config)
      report = File.join(sandbox.root, "report.json")
      FileUtils.rm_f(report)
      bundle = load_bundle(bundle_dir, settings: { servers: { small: { command: server(report), **config } } }, host: { cwd: cwd })
      bundle.run_inits
      ran = File.file?(report)
      report_of(report)["cwd"] if ran
    ensure
      bundle&.shutdown
    end

    it "is the server's: one start serves every worktree, subfolder and project" do
      folders = sandbox.worktrees
      sub = File.join(folders.one, "sub").tap { |dir| FileUtils.mkdir_p(dir) }

      expect(start_in(folders.one)).to eq(folders.one)
      expect([folders.two, folders.main, sub, folders.plain, folders.one].map { |dir| start_in(dir) }).to all(be_nil)
    end

    it "is made again when the server's command, env: or cwd: changes" do
      folders = sandbox.worktrees
      expect(start_in(folders.one, cwd: folders.main)).to eq(folders.main)
      expect(start_in(folders.two, cwd: folders.main)).to be_nil
      expect(start_in(folders.two, cwd: folders.plain)).to eq(folders.plain)
      expect(start_in(folders.two, cwd: folders.plain, env: { "A" => "1" })).to eq(folders.plain)
      expect(start_in(folders.two)).to eq(folders.two)
    end
  end
end
