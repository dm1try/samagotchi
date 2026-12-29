# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "samagotchi/plugin/runtime"
require "samagotchi/guardrails/load_failures"
require "samagotchi/memory_bundle/installer"
require "yaml"
require "digest"

# Plugin::Runtime alone (no Engine): what runs, the pending load, the
# start lines, the one switch mutex.
RSpec.describe Samagotchi::Plugin::Runtime do
  subject(:runtime) { described_class.new(failures: failures, guard_failures: Samagotchi::Guardrails::LoadFailures.new) }

  let(:failures) { Samagotchi::Guardrails::LoadFailures.new }

  def source(text = "class Plugin; end\n")
    Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/x/plugin.rb", text]])
  end

  def record(bundle, namespace = Module.new, text: "class Plugin; end\n")
    src = source(text)
    Samagotchi::Plugin::LoadRecord.new(bundle: bundle, code_hash: src.code_hash, namespace: namespace, counts: { hooks: 1 },
                                       guard: false, source: src, origin: Samagotchi::Plugin::Origin.new(kind: :start))
  end

  it "keeps a load's record and makes its version the running one" do
    loaded = record("b")
    runtime.loaded(loaded)

    expect(runtime.record(:b)).to equal(loaded)
    expect(runtime.versions.running("b").code_hash).to eq(loaded.code_hash)
    expect(runtime.record("other")).to be_nil
  end

  it "logs a version it could not keep and still keeps the record" do
    allow(runtime.versions).to receive(:ran).and_raise(RuntimeError, "keep broke")
    allow(Samagotchi::Log).to receive(:warn)
    runtime.loaded(loaded = record("b"))

    expect(runtime.record("b")).to equal(loaded)
    expect(Samagotchi::Log).to have_received(:warn).with(:plugins, "plugin_version_keep_failed", hash_including(bundle: "b"))
  end

  it "says which load runs: no record runs, the record's, and the pending one until it clears" do
    old = Module.new
    fresh = Module.new
    expect(runtime.runs?("b", old)).to be true

    runtime.loaded(record("b", old))
    expect([runtime.runs?("b", old), runtime.runs?("b", fresh)]).to eq([true, false])

    runtime.pending("b", fresh)
    expect([runtime.pending_load("b"), runtime.runs?("b", fresh)]).to eq([fresh, true])
    runtime.pending("b", nil)
    expect([runtime.pending_load("b"), runtime.runs?("b", fresh)]).to eq([nil, false])
  end

  describe "the agent's waiting switches (plan D)" do
    def waiting(bundle, text, form: :from)
      hash = source(text).code_hash
      runtime.versions.keep(bundle, source(text), origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/x"))
      runtime.versions.hold(bundle, hash)
      described_class::Waiting.new(bundle: bundle, form: form, code_hash: hash, running: nil, test: true, at: Time.now)
    end

    it "parks one per bundle: a second replaces the first and releases its hash" do
      first = waiting("probe", "class Plugin # 1\nend\n")
      second = waiting("probe", "class Plugin # 2\nend\n")
      expect(runtime.park(first)).to be_nil
      expect(runtime.park(second)).to eq(first)

      expect(runtime.versions.held?("probe", first.code_hash)).to be false
      expect(runtime.versions.held?("probe", second.code_hash)).to be true
      expect([runtime.waiting?, runtime.waiting("probe")]).to eq([true, second])
      expect(second.line).to eq("/reload probe --to #{second.code_hash} --yes")
    end

    it "takes them all off the list, holds kept; drops them all with their holds released" do
      one = waiting("probe", "class Plugin # 1\nend\n")
      runtime.park(one)
      expect(runtime.take_waiting).to eq([one])
      expect(runtime.waiting?).to be false
      expect(runtime.versions.held?("probe", one.code_hash)).to be true
      runtime.release(one)

      two = waiting("probe", "class Plugin # 2\nend\n")
      runtime.park(two)
      expect(runtime.drop_waiting).to eq([two])
      expect([runtime.waiting?, runtime.versions.held?("probe", two.code_hash)]).to eq([false, false])
    end

    it "words an out's line with no hash" do
      out = described_class::Waiting.new(bundle: "probe", form: :out, code_hash: nil, running: "ab", test: true, at: Time.now)
      expect(out.line).to eq("/reload probe --out --yes")
    end
  end

  describe "#unloaded (a test bundle taken out)" do
    it "drops the record and counts no load of the bundle as running until its next load, a pending one first" do
      old = Module.new
      runtime.loaded(record("b", old))
      runtime.loaded(record("c"))

      expect(runtime.unloaded("b").namespace).to equal(old)
      expect(runtime.record("b")).to be_nil
      expect([runtime.runs?("b", old), runtime.runs?("b", Module.new), runtime.out?("b")]).to eq([false, false, true])
      expect(runtime.record("c")).not_to be_nil

      fresh = Module.new
      runtime.pending("b", fresh)
      expect([runtime.runs?("b", fresh), runtime.runs?("b", old)]).to eq([true, false])
      runtime.loaded(record("b", fresh))
      runtime.pending("b", nil)
      expect([runtime.runs?("b", fresh), runtime.runs?("b", old), runtime.out?("b")]).to eq([true, false, false])
    end

    it "keeps the mark when a load's switch is undone (its pending load clears with no record)" do
      runtime.loaded(record("b"))
      runtime.unloaded("b")
      fresh = Module.new
      runtime.pending("b", fresh)
      runtime.pending("b", nil)
      expect([runtime.runs?("b", fresh), runtime.out?("b")]).to eq([false, true])
    end

    it "gives no state row for a bundle that is out" do
      allow(Samagotchi::InstalledBundles).to receive(:standings).and_return([])
      runtime.loaded(record("b"))
      runtime.switching { runtime.unloaded("b") }
      expect(runtime.state).to eq([])
    end
  end

  it "counts the new load as running for a reader that sees the old record while the switch finishes" do
    old = Module.new
    fresh = Module.new
    runtime.loaded(record("b", old))
    runtime.pending("b", fresh)
    # The switch's last two steps land just after the reader took the record.
    allow(runtime).to receive(:record).and_wrap_original do |original, bundle| # rubocop:disable RSpec/SubjectStub -- the one seam between runs?'s two reads
      taken = original.call(bundle)
      runtime.loaded(record("b", fresh, text: "class Plugin; end # new\n"))
      runtime.pending("b", nil)
      taken
    end

    expect(runtime.runs?("b", fresh)).to be true
  end

  it "takes the start lines once, says them, and drops one bundle's at its switch" do
    dir = Dir.mktmpdir("runtime-start-")
    File.write(File.join(dir, Samagotchi::Plugin::StartLines::FILE), JSON.generate("bundles" => { "b" => "ab" * 32, "c" => "cd" * 32 }))
    allow(Samagotchi::InstalledBundles).to receive(:standing).and_return(Struct.new(:record).new(Struct.new(:plugin).new(true)))

    text = runtime.take_start_lines(dir)
    expect(text).to eq("b ran another version (abababab) until its worker left; this worker could not load it; " \
                       "c ran another version (cdcdcdcd) until its worker left; this worker could not load it")
    expect(File.exist?(File.join(dir, Samagotchi::Plugin::StartLines::FILE))).to be false
    expect(runtime.start_text).to eq(text)
    expect(runtime.drop_start_line("b")).to start_with("b ran another version")
    expect(runtime.drop_start_line("b")).to be_nil
    expect(runtime.start_text).to start_with("c ran another version")
    expect(runtime.take_start_lines(dir)).to be_nil
  ensure
    FileUtils.rm_rf(dir)
  end

  it "takes no mutex for the lock-free readers while a switch holds it" do
    runtime.loaded(record("b"))
    runtime.switching do
      reader = Thread.new { [runtime.record("b"), runtime.runs?("b", Module.new), runtime.start_text, runtime.pending_load("b")] } # thread-ok: joined here
      expect(join!(reader, "the lock-free reader", timeout: 2).value.first).to be(runtime.record("b"))
    end
  end

  it "lists a bundle's kept versions as plain data: running, loaded, read, refused, asked, never bytes" do
    first = record("b")
    runtime.loaded(first)
    runtime.loaded(trial = record("b", text: "class Plugin; end # trial\n"))
    read = source("class Plugin; end # read\n")
    runtime.versions.keep("b", read, origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/w/b"))
    runtime.versions.refused("b", read.code_hash, "manifest.yml does not read")
    asked = source("class Plugin; end # asked\n")
    runtime.versions.keep("b", asked, origin: Samagotchi::Plugin::Origin.new(kind: :installed))
    runtime.versions.asked("b", asked.code_hash)

    rows = runtime.kept("b")
    expect(rows).to be_frozen
    expect(rows.map { |row| row.values_at(:hash, :state) }).to eq(
      [[trial.code_hash, "running"], [first.code_hash, "loaded"], *rows.drop(2).map { |row| [row[:hash], "read"] }]
    )
    expect(rows.first.keys).to eq(%i[hash state failure refused asked dropped origin ran_at])
    expect(rows.first[:ran_at]).to match(/\A\d{4}-\d\d-\d\dT.*Z\z/)
    expect(rows.find { |row| row[:hash] == read.code_hash })
      .to include(refused: "manifest.yml does not read", dropped: false, ran_at: nil, origin: { kind: "folder", path: "/w/b" })
    expect(rows.find { |row| row[:hash] == asked.code_hash }).to include(asked: true, origin: { kind: "installed", path: nil })
    expect(rows.flat_map(&:values)).to all(satisfy { |value| !value.is_a?(String) || value.frozen? })
    expect(runtime.kept("other")).to eq([])
  end

  describe "#state" do
    let(:tmpdir) { Dir.mktmpdir("runtime-state-") }

    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

    after { FileUtils.rm_rf(tmpdir) }

    def install(name, text, required: false, force: false)
      src = File.join(tmpdir, "src-#{name}")
      FileUtils.mkdir_p(src)
      File.write(File.join(src, "plugin.rb"), text)
      plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(text)}" }
      plugin["required"] = true if required
      File.write(File.join(src, "manifest.yml"), YAML.dump("name" => name, "version" => "1.2.0", "files" => {}, "plugin" => plugin))
      Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, force: force).run
    end

    def installed_record(name, namespace = Module.new, no_reload: nil, counts: { hooks: 2, tools: 0 }, names: nil)
      dir = Samagotchi::InstalledBundles::Dir.new(name: name)
      src = Samagotchi::Plugin::Source.read(dir.plugin_files(dir.record))
      Samagotchi::Plugin::LoadRecord.new(bundle: name, code_hash: src.code_hash, namespace: namespace, counts: counts,
                                         guard: false, source: src, origin: Samagotchi::Plugin::Origin.new(kind: :start),
                                         no_reload: no_reload, names: names)
    end

    before { FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir) }

    it "gives a row per installed plugin in order, then one that runs but left the disk, as plain data" do
      install("alpha", "class Plugin; end\n")
      install("beta", "class Plugin; end # broken\n")
      install("gamma", "class Plugin; end # later\n")
      runtime.loaded(installed_record("alpha"))
      failures.add(Samagotchi::Plugin::Loader.failure_label("beta", "plugin.rb"), "SyntaxError: x" * 100, required: false,
                   location: "plugin.rb:1")
      runtime.loaded(record("gone"))

      rows = runtime.state
      expect(rows).to be_frozen
      expect(rows.map(&:bundle)).to eq(%w[alpha beta gamma gone])
      alpha, beta, gamma, gone = rows
      expect(alpha.to_h).to include(state: "running", origin: { kind: "start", path: nil }, registered: { hooks: 2 }, names: nil,
                                    guard: false,
                                    failure: nil, back: nil, kept: 1, left: nil, reload: { can: true })
      expect(alpha.installed).to eq(version: "1.2.0", hash: alpha.code_hash, dev: false, path: nil)
      expect(alpha.since).to match(/\A\d{4}-\d\d-\d\dT/)
      expect(beta.to_h).to include(state: "failed_to_load", code_hash: nil, origin: nil, registered: {}, reload: { can: true })
      expect(beta.failure).to eq(kind: "load", reason: ("SyntaxError: x" * 100)[0, 500], location: "plugin.rb:1")
      expect(gamma.to_h).to include(state: "not_loaded", failure: nil, reload: { can: true })
      expect(gone.to_h).to include(state: "running", installed: nil, reload: { can: false, why: "out_only", detail: nil })
      expect(alpha.to_wire.keys).to eq(%i[bundle state hash origin since registered names guard failure back kept left installed reload waiting out])
      expect(alpha.to_wire[:hash]).to eq(alpha.code_hash)
    end

    it "names what a test bundle registered on its row, as plain frozen strings (plan C3)" do
      text = "class Plugin # probe\nend\n"
      names = { commands: ["/probe"], tools: %w[probe_search probe_read], hooks: ["before_turn"] }
      runtime.loaded(Samagotchi::Plugin::LoadRecord.new(
        bundle: "probe", code_hash: source(text).code_hash, namespace: Module.new, counts: { commands: 1, tools: 2, hooks: 2 },
        guard: false, source: source(text), origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/x"), names: names
      ))

      probe = runtime.state.find { |row| row.bundle == "probe" }
      expect(probe.names).to eq(names)
      expect(probe.to_wire).to include(registered: { commands: 1, tools: 2, hooks: 2 }, names: names)
      expect(deep_frozen?(probe.names)).to be true
    end

    it "shows the agent's waiting switch on its row, a test bundle that runs nothing yet too (plan D)" do
      install("alpha", "class Plugin; end\n")
      runtime.loaded(installed_record("alpha"))
      text = "class Plugin # probe\nend\n"
      runtime.versions.keep("probe", source(text), origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/x"))
      runtime.park(described_class::Waiting.new(bundle: "probe", form: :from, code_hash: source(text).code_hash, running: nil,
                                                test: true, at: Time.now))

      alpha, probe = runtime.state
      expect(alpha.waiting).to be_nil
      expect(probe.to_h).to include(bundle: "probe", state: "not_loaded", installed: nil)
      expect(probe.waiting).to eq(form: "from", hash: source(text).code_hash, asked_by: "agent")
      expect(probe.to_h.reject { |_, v| deep_frozen?(v) }.keys).to eq([])
    end

    # Every string, hash and array in +value+ is frozen.
    def deep_frozen?(value)
      case value
      when Hash then value.frozen? && value.all? { |_, item| deep_frozen?(item) }
      when Array then value.frozen? && value.all? { |item| deep_frozen?(item) }
      when String then value.frozen?
      else true
      end
    end

    it "freezes every string of a row, copying the texts it took, which stay as they were" do
      install("alpha", "class Plugin; end\n")
      runtime.loaded(installed_record("alpha"))
      runtime.versions.failed("alpha", runtime.record("alpha").code_hash, hook: +"plugin.rb (bundle alpha) before_turn hook",
                                                                             error: +"boom")
      File.write(File.join(Samagotchi::InstalledBundles.dir, "alpha", "manifest.json"), "{not json")
      refusal = Samagotchi::InstalledBundles.standing("alpha").refusal.text

      row = runtime.state.first
      expect(row.to_h.values).to all(satisfy { |value| deep_frozen?(value) })
      expect(row.reload).to include(can: false, why: "refused", detail: refusal)
      expect { row.reload[:detail] << "x" }.to raise_error(FrozenError)
      expect { row.failure[:error] << "x" }.to raise_error(FrozenError)
      expect(Samagotchi::InstalledBundles.standing("alpha").refusal.text).to eq(refusal)
      # The kept version's own text is copied, not frozen in place.
      expect(runtime.versions.running("alpha").failure.error).to eq("boom").and(satisfy { |text| !text.frozen? })
    end

    it "says a hook failure, --back's hash, an out-of-scope plugin and a guard" do
      install("alpha", "class Plugin; end\n")
      install("beta", "class Plugin; end # b\n", required: true)
      first = installed_record("alpha")
      runtime.loaded(first)
      runtime.loaded(record("alpha", text: "class Plugin; end # trial\n"))
      runtime.versions.failed("alpha", runtime.record("alpha").code_hash, hook: "plugin.rb (bundle alpha) before_turn hook", error: "boom")
      runtime.loaded(installed_record("beta").with(counts: { inits: 1 }))

      alpha, beta = runtime.state
      expect(alpha.to_h).to include(failure: { kind: "hook", hook: "plugin.rb (bundle alpha) before_turn hook", error: "boom" },
                                    back: first.code_hash, kept: 2)
      expect(beta.reload).to eq(can: false, why: "guard", detail: nil)
      runtime.loaded(installed_record("beta"))
      expect(runtime.state.last.reload).to eq(can: false, why: "guard", detail: nil)
    end

    it "reports the running plugin's no_reload signal in its state" do
      install("alpha", "class Plugin; end\n")
      runtime.loaded(installed_record("alpha", no_reload: "keep the connection"))

      expect(runtime.state.first.reload).to eq(can: false, why: "no_reload", detail: "keep the connection")
    end

    it "allows a plugin that registered peers to reload in its state" do
      install("alpha", "class Plugin; end\n")
      runtime.loaded(installed_record("alpha", counts: { peers: 1 }))

      expect(runtime.state.first.reload).to eq(can: true)
    end

    it "decision-card's runtime row says it can reload" do
      install("decision-card", "class Plugin; end\n", force: true)
      runtime.loaded(installed_record("decision-card", counts: { services: 1 }))

      expect(runtime.state.first.reload).to eq(can: true)
    end

    it "github-pr's runtime row says it can reload" do
      install("github-pr", "class Plugin; end\n", force: true)
      runtime.loaded(installed_record("github-pr", counts: { inits: 1 }))

      expect(runtime.state.first.reload).to eq(can: true)
    end

    it "mcp's runtime row says it can reload" do
      install("mcp", "class Plugin; end\n", force: true)
      runtime.loaded(installed_record("mcp", counts: { tool_sources: 1 }))

      expect(runtime.state.first.reload).to eq(can: true)
    end

    it "coordinator's runtime state says it can reload and names toolkit coordinator, toolkit coding" do
      install("coordinator", "class Plugin; end\n", force: true)
      runtime.loaded(installed_record("coordinator", names: { toolkits: %w[coordinator coding] }))

      row = runtime.state.find { |item| item.bundle == "coordinator" }

      expect(row.reload).to eq(can: true)
      expect(row.names).to include(toolkits: %w[coordinator coding])
    end
  end
end
