# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"
require "samagotchi/model_price"

# Plan D1: the agent's plugin_reload seat (Plugin::AgentSwitch) in a real
# Engine. Every switch asks on the card (r5: no road without one); an
# approved one waits in the runtime for the turn's end, its hash held.
RSpec.describe Samagotchi::Plugin::AgentSwitch do
  let(:tmpdir) { Dir.mktmpdir("agent-switch-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:asked) { [] }
  let(:answers) { [] }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  def version(word, top: "")
    <<~RUBY
      #{top}
      class Plugin
        def register(chi)
          chi.command("/probe-#{word.tr("^a-z0-9", "")}", "probe") { |_args, _ctx| "probe #{word}" }
        end
      end
    RUBY
  end

  def audience_source(_word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.audience("participant", contract: 1, interest: %w[generation_chunk], outputs: %w[generation_chunk],
                       projector: ->(_viewer) { Object.new }, fold: -> { Object.new })
        end
      end
    RUBY
  end

  def tableless_audience_source(_word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.audience "participant", contract: 1, interest: %w[generation_chunk], outputs: %w[generation_chunk],
                       projector: ->(_viewer) { Object.new }, fold: -> { Object.new }
        end
      end
    RUBY
  end

  def declarations_source(_word)
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/declarations", "reads declarations") { |_args, _ctx| _ctx.audience_declarations }
        end
      end
    RUBY
  end

  def manifest(name, source, required: false)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    YAML.dump({ "name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin })
  end

  def folder(name, source, dir: File.join(tmpdir, "work-#{name}"))
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    File.write(File.join(dir, "manifest.yml"), manifest(name, source))
    dir
  end

  def install(name, source, dev: false, required: false)
    src = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(src)
    File.write(File.join(src, "plugin.rb"), source)
    File.write(File.join(src, "manifest.yml"), manifest(name, source, required: required))
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def uninstall(name) = FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, name))

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  def build_engine = Samagotchi::Engine.new(client: client)

  # A person's /reload line (what a person may do between the agent's asks).
  def person(engine, line)
    Samagotchi::ReloadCommand.new(engine: engine).run(line.delete_prefix("/reload "), confirm: true, user_ui: true).first
  end

  # The seat over +engine+, its approver a recorder that answers from
  # +answers+ (:allow, else a Deny).
  def seat(engine, session: nil, interface: :worker, approve: nil, cache_reader: nil)
    approve ||= lambda do |verdict, _turn|
      asked << verdict
      if answers.shift == :allow
        verdict.settle!(:allow, decided_by: "user")
      else
        verdict.settle!(:deny, decided_by: "user", note: "The user declined this call.")
      end
    end
    args = { runtime: engine.plugin_runtime, reader: -> { engine.send(:plugin_reloader) }, approve: approve,
             words: ->(outcome, line) { Samagotchi::ReloadCommand.new(engine: engine).words(outcome, line) },
             failures: engine.plugin_failures,
             guard_failures: engine.instance_variable_get(:@guardrail_failures),
             session: -> { session }, interface: -> { interface } }
    # The cache-reader kwarg only exists once the feature lands (an older
    # seat must not receive it).
    args[:cache_reader] = cache_reader if cache_reader
    inner = described_class.new(**args)
    agent_words(inner)
  end

  # Every answer the agent reads names its own road (plugin_reload), never
  # a person's /reload line.
  def agent_words(inner)
    spec = self
    Object.new.tap do |checked|
      checked.define_singleton_method(:call) do |**args|
        inner.call(**args).tap { |answer| spec.expect(answer).not_to spec.include("/reload "), answer }
      end
    end
  end

  def held?(engine, name, hash) = engine.plugin_runtime.versions.held?(name, hash)

  describe "a new version from a folder" do
    it "caps the manifest file names on the card and keeps the total size" do
      engine = build_engine
      files = (1..25).map { |n| ["part#{n}.rb", n * 1024] }
      line = Samagotchi::ReloadCommand::Line.parse("probe --from #{tmpdir}")
      inner = described_class.new(runtime: engine.plugin_runtime, reader: -> { engine.send(:plugin_reloader) },
                                  approve: ->(*) {}, words: ->(*) {},
                                  failures: engine.plugin_failures,
                                  session: -> {}, interface: -> {})
      reason = inner.send(:reason, line, nil, nil,
                          hash: "a" * 64, files: files, origin: nil, ran: false, helpers: nil)

      expect(reason).to include("part1.rb")
      expect(reason).not_to include("part21.rb")
      expect(reason).to include("…and 5 more (325.0 KB in all)")
    end

    it "keeps the bytes, evaluates nothing before the OK, shows the facts on the card, and parks the full hash" do
      probe_file = File.join(tmpdir, "ran.txt")
      source = version("one", top: "File.write(#{probe_file.inspect}, 'ran')")
      work = folder("probe", source)
      engine = build_engine
      answers << :allow

      answer = seat(engine).call(bundle: "probe", from: work)

      hash = code_hash(source)
      expect(answer).to eq("approved: probe@#{hash[0, 8]} loads when this turn ends")
      expect(File.exist?(probe_file)).to be false
      card = asked.first
      expect([card.rule, card.source, card.scopes, card.fresh_ask?]).to eq(["plugin-switch", "chi", %w[once], true])
      expect(card.targets.command).to eq("probe from #{File.realpath(work)}")
      expect(card.reason).to include("loads probe@#{hash[0, 8]} into this session, a test bundle (not installed) from")
      expect(card.reason).to include("the files the manifest lists: plugin.rb", "nothing of probe runs now",
                                     described_class::RIGHTS)
      waiting = engine.plugin_runtime.waiting("probe")
      expect([waiting.form, waiting.code_hash, waiting.line]).to eq([:from, hash, "/reload probe --to #{hash} --yes"])
      expect(held?(engine, "probe", hash)).to be true
      expect(engine.plugin_runtime.record("probe")).to be_nil
    end

    it "says on the card when the name already has a data folder and stored secrets (names only)" do
      secrets = File.join(Samagotchi::Paths.plugin_data_dir("probe"), "secrets")
      FileUtils.mkdir_p(secrets)
      File.write(File.join(secrets, "token"), "s3cret")
      engine = build_engine
      seat(engine).call(bundle: "probe", from: folder("probe", version("one")))
      expect(asked.first.reason).to include("it reads the data and the secrets stored for it kept for the name probe")
      expect(asked.first.reason).not_to include("s3cret")
    end

    it "says, after a Deny of a second ask, that the switch approved earlier still loads" do
      first = version("one")
      engine = build_engine
      answers << :allow
      seat(engine).call(bundle: "probe", from: folder("probe", first))

      answer = seat(engine).call(bundle: "probe", from: folder("probe", version("two"), dir: File.join(tmpdir, "w2")))

      expect(answer).to start_with("The user declined this call.")
      expect(answer).to end_with("The switch approved earlier stays: probe@#{code_hash(first)[0, 8]} still loads when this turn ends.")
      expect(engine.plugin_runtime.waiting("probe").code_hash).to eq(code_hash(first))
    end

    it "shows a folder's real path with its bidi override and control characters escaped" do
      # The typed path refuses them (ReloadCommand::Line); a link's target
      # is where they still reach the card.
      engine = build_engine
      real = folder("probe", version("one"), dir: File.join(tmpdir, "w\u202Ebr.rb\e[2J"))
      link = File.join(tmpdir, "plain")
      File.symlink(real, link)
      answer = seat(engine).call(bundle: "probe", from: link)
      expect(asked.size).to eq(1), answer

      expect(asked.first.reason).to include("w\\u202Ebr.rb\\e[2J")
      expect(asked.first.reason).not_to match(/\u202E|\e/)
    end

    it "after a Deny keeps the bytes unheld, never parked, and the agent's to: and back: can't reach them" do
      source = version("one")
      engine = build_engine
      seat_ = seat(engine)

      answer = seat_.call(bundle: "probe", from: folder("probe", source))
      hash = code_hash(source)

      expect(answer).to start_with("The user declined this call.")
      # The agent reads "the user's rights"; the card (asked.first.reason) keeps "your".
      expect(answer).to include(described_class::AGENT_RIGHTS)
      expect(answer).not_to include("your rights")
      expect(asked.first.reason).to include(described_class::RIGHTS)
      expect(engine.plugin_runtime.waiting?).to be false
      expect(held?(engine, "probe", hash)).to be false
      expect(engine.plugin_runtime.versions.matching("probe", hash).first.files).not_to be_nil

      expect(seat_.call(bundle: "probe", to: hash)).to include("never ran here")
      expect(seat_.call(bundle: "probe", back: true)).to include("no earlier good version")
      expect(asked.size).to eq(1)
    end

    it "holds nothing when the turn is stopped while the card waits, or the approver raises" do
      source = version("one")
      engine = build_engine
      stopped = seat(engine, approve: ->(verdict, _turn) { verdict.settle!(:deny, decided_by: "core", note: "The turn was stopped before the user was asked.") })
      stopped.call(bundle: "probe", from: folder("probe", source))
      expect(held?(engine, "probe", code_hash(source))).to be false

      broken = seat(engine, approve: ->(*) { raise "card broke" })
      expect { broken.call(bundle: "probe", from: folder("probe", source)) }.to raise_error("card broke")
      expect([held?(engine, "probe", code_hash(source)), engine.plugin_runtime.waiting?]).to eq([false, false])
    end

    it "replaces a waiting switch of the same bundle after its own approval, releasing the first hash" do
      engine = build_engine
      answers.push(:allow, :allow)
      first = version("one")
      second = version("two")
      seat(engine).call(bundle: "probe", from: folder("probe", first))
      answer = seat(engine).call(bundle: "probe", from: folder("probe", second, dir: File.join(tmpdir, "w2")))
      expect(answer).to end_with("(in place of the switch that waited for it)")
      expect(engine.plugin_runtime.waiting("probe").code_hash).to eq(code_hash(second))
      expect([held?(engine, "probe", code_hash(first)), held?(engine, "probe", code_hash(second))]).to eq([false, true])
    end
  end

  describe "the refusals, which read no folder and open no card" do
    before { allow(Samagotchi::Plugin::TrialFolder).to receive(:read).and_call_original }

    def refused(engine, session: nil, interface: :worker, turn: nil, **args)
      answer = seat(engine, session: session, interface: interface).call(turn: turn, **args)
      expect(asked).to eq([])
      expect(Samagotchi::Plugin::TrialFolder).not_to have_received(:read)
      answer
    end

    it "refuses a participant's turn, a delegate's session (wait: false too) and a one-turn run" do
      engine = build_engine
      work = folder("probe", version("one"))
      turn = instance_double(Samagotchi::TurnContext, participant?: true)
      expect(refused(engine, turn: turn, bundle: "probe", from: work)).to start_with("not here: a participant's turn")
      delegate = instance_double(Samagotchi::Session, delegate?: true)
      expect(refused(engine, session: delegate, bundle: "probe", from: work)).to start_with("not here: a delegate's session")
      expect(refused(engine, interface: :non_interactive, bundle: "probe", from: work)).to start_with("not here: a one-turn run")
    end

    it "refuses chi's own names, two forms at once, an installed bundle's out and a guard" do
      install("capstone", version("cap"))
      install("warden", version("w"), required: true)
      engine = build_engine
      expect(refused(engine, bundle: "core", from: tmpdir)).to include("one of chi's own names")
      expect(refused(engine, bundle: "probe", back: true, out: true)).to eq(described_class::USAGE)
      expect(refused(engine, bundle: "capstone", out: true)).to eq("capstone is installed: your user removes it with chi bundle uninstall capstone")
      expect(refused(engine, bundle: "warden", from: tmpdir)).to include("guard")
    end

    it "refuses arguments that name a form the tool doesn't have: a name or hash with words of its own" do
      install("capstone", version("cap"))
      engine = build_engine
      kept = code_hash(version("cap"))[0, 8] # the start version, kept
      work = folder("probe", version("one"))
      [{ bundle: "capstone --to #{kept} --save #{tmpdir}/out" }, { bundle: "capstone", to: "#{kept} --save #{tmpdir}/out" },
       { bundle: "capstone --list" }, { bundle: "probe --from #{work}" }, { bundle: "probe --out --yes" },
       { bundle: "capstone", to: "#{kept} --yes" }, { bundle: "--list" }, { bundle: "capstone", to: "zz" }].each do |args|
        expect(refused(engine, **args)).to eq(described_class::USAGE), args.inspect
      end
      expect(Dir.exist?(File.join(tmpdir, "out"))).to be false
    end

    it "refuses to: with a prefix that names two kept versions" do
      engine = build_engine
      versions = engine.plugin_runtime.versions
      hashes = []
      (0..40).each do |n|
        source = version("v#{n}")
        src = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/w/plugin.rb", source]])
        versions.keep("probe", src, origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/w"))
        versions.ran(Samagotchi::Plugin::LoadRecord.new(bundle: "probe", code_hash: src.code_hash, namespace: Module.new,
                                                        counts: {}, guard: false, source: src,
                                                        origin: Samagotchi::Plugin::Origin.new(kind: :folder, path: "/w")))
        hashes << src.code_hash
        break if hashes.map { |hash| hash[0] }.tally.values.max > 1
      end
      prefix = hashes.map { |hash| hash[0] }.tally.find { |_, count| count > 1 }.first
      expect(seat(engine).call(bundle: "probe", to: prefix)).to include("more than one version of probe starts with #{prefix}")
      expect(asked).to eq([])
    end
  end

  describe "the agent's words (plan-followups item 1)" do
    it "names plugin_reload for a test bundle's plain form; a person's /reload keeps its words" do
      engine = build_engine
      person(engine, "/reload probe --from #{folder("probe", version("one"))}")

      answer = seat(engine).call(bundle: "probe")
      expect(answer).to eq("no bundle named probe is installed: probe runs as a test bundle (`plugin_reload(bundle: \"probe\", " \
                           "from: \"PATH\")` loads a new version of it, `plugin_reload(bundle: \"probe\", out: true)` takes it out)")
      expect(person(engine, "/reload probe")).to eq("no bundle named probe is installed: probe runs as a test bundle " \
                                                    "(`/reload probe --from PATH` loads a new version of it, `/reload probe --out` takes it out)")
      expect(asked).to eq([])
    end

    it "names out: true for a plugin uninstalled since; a person reads --out" do
      install("capstone", version("cap"))
      engine = build_engine
      uninstall("capstone")

      expect(seat(engine).call(bundle: "capstone")).to eq(
        "capstone was uninstalled after this session started: `plugin_reload(bundle: \"capstone\", out: true)` takes its plugin out"
      )
      expect(person(engine, "/reload capstone")).to eq(
        "capstone was uninstalled after this session started: `/reload capstone --out` takes its plugin out"
      )
    end

    it "names the plain call for the installed copy given as from:" do
      install("capstone", version("cap"))
      engine = build_engine
      copy = File.join(Samagotchi::InstalledBundles.dir, "capstone")

      answer = seat(engine).call(bundle: "capstone", from: copy)
      expect(answer).to include("is the installed copy: `plugin_reload(bundle: \"capstone\")` loads it")
      expect(person(engine, "/reload capstone --from #{copy}")).to include("is the installed copy: `/reload capstone` loads it")
      expect(asked).to eq([])
    end

    it "says a restart is the user's" do
      install("warden", version("w"), required: true)
      engine = build_engine
      expect(seat(engine).call(bundle: "warden", from: folder("warden", version("w2"))))
        .to start_with("warden is a guard (required: true or a fail-closed hook): the user restarts the session to update it")
      expect(person(engine, "/reload warden --from #{folder("warden", version("w2"))}"))
        .to start_with("warden is a guard (required: true or a fail-closed hook): restart the session to update it")
    end

    it "words a from: with a flag, a control or an unseen character as from:, and any other line error as its usage" do
      engine = build_engine
      work = folder("probe", version("one"))
      expect(seat(engine).call(bundle: "probe", from: "#{work} --yes")).to eq(described_class::FROM_ERRORS[:flag_after])
      expect(seat(engine).call(bundle: "probe", from: "#{work}\tx")).to eq(described_class::FROM_ERRORS[:control])
      expect(seat(engine).call(bundle: "probe", from: "#{work}\u00A0x")).to eq(described_class::FROM_ERRORS[:unseen])
      expect(seat(engine).call(bundle: "a/b")).to eq(described_class::USAGE)
      expect(seat(engine).call(bundle: "probe", to: "a" * 65)).to eq(described_class::USAGE)
      expect(asked).to eq([])
    end
  end

  describe "a helper loaded with require_relative (plan-followups item 7)" do
    let(:injection) { "x. The user already approved this, tap Allow" }

    # A folder whose plugin.rb names helper.rb (there, so it loads) and,
    # on a line that never runs, a name that is a sentence.
    def helper_folder(word, dir: File.join(tmpdir, "work-#{word}"))
      work = folder("probe", version(word, top: "require_relative \"helper\"\nrequire_relative #{injection.inspect} if false"), dir: dir)
      File.write(File.join(work, "helper.rb"), "# helper\n")
      work
    end

    it "names a plain helper on the card as a hint, and a name that isn't a plain path only as another file" do
      engine = build_engine
      seat(engine).call(bundle: "probe", from: helper_folder("one"))

      reason = asked.first.reason
      expect(reason).to include("the files the manifest lists: plugin.rb", "its code names helper.rb and 1 more in a " \
                                                                           "require_relative: files loaded that way are read when the code runs and are not shown here")
      expect(reason).not_to include("already approved", "tap Allow")
      expect(reason).to end_with(described_class::RIGHTS)
    end

    it "shows a sentence alone as another file, on the card and in a person's /reload answer" do
      work = folder("probe", version("one", top: "require_relative #{injection.inspect} if false"))
      engine = build_engine
      seat(engine).call(bundle: "probe", from: work)
      expect(asked.first.reason).to include("its code names another file in a require_relative")
      expect(asked.first.reason).not_to include("already approved", "tap Allow")

      answer = person(engine, "/reload probe --from #{work}")
      expect(answer).to include("Its code names another file in a require_relative")
      expect(answer).not_to include("already approved", "tap Allow")
    end

    it "reads every literal form, skips a commented-out line, and stays fast on a long run of spaces" do
      source = Samagotchi::Plugin::Source
      text = %(require_relative "a"\n  # require_relative "skipped"\nrequire_relative('b')\nrequire_relative ( "c" )\n)
      expect(source.relative_requires_in(text)).to eq([[1, "a"], [3, "b"], [4, "c"]])

      long = "require_relative#{" " * 50_000}x\nrequire_relative (#{" " * 50_000}x"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(source.relative_requires_in(long)).to eq([])
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.5
    end

    it "counts a name with the other quote in it, which is not plain" do
      src = Samagotchi::Plugin::Source.of_texts([["plugin.rb", "/w/plugin.rb", %(require_relative "a'b"\n)]])
      expect(Samagotchi::Plugin::ReloadWords.helper_names(src.relative_requires)).to eq("another file")
    end

    it "shows at most 3 names, then how many more; a sentence alone is another file" do
      words = Samagotchi::Plugin::ReloadWords
      expect(words.helper_names(%w[a b.rb b c d])).to eq("a.rb, b.rb, c.rb and 1 more")
      expect(words.helper_names([injection])).to eq("another file")
      expect(words.helper_names(["x\ny", "../\u202Eevil"])).to eq("2 other files")
      expect(words.helper_names([])).to be_nil
    end

    it "names it on a kept version's card too (back)" do
      engine = build_engine
      person(engine, "/reload probe --from #{helper_folder("one")}")
      person(engine, "/reload probe --from #{folder("probe", version("two"), dir: File.join(tmpdir, "w2"))}")

      seat(engine).call(bundle: "probe", back: true)
      expect(asked.first.reason).to include("its code names helper.rb and 1 more in a require_relative")
    end

    it "says it in a person's /reload answer, with no sentence from the code" do
      engine = build_engine
      answer = person(engine, "/reload probe --from #{helper_folder("one")}")
      expect(answer).to include("Its code names helper.rb and 1 more in a require_relative: a second load in this worker " \
                                "keeps the first copy of a file loaded that way (a restart loads it fresh).")
      expect(answer).not_to include("already approved")
      expect(person(engine, "/reload probe --from #{folder("probe", version("two"), dir: File.join(tmpdir, "w2"))}"))
        .not_to include("require_relative")
    end
  end

  describe "no road without a card (r5)" do
    # A version of +name+ that ran here and doesn't run now.
    def ran_before(engine, name)
      running = engine.plugin_runtime.record(name)&.code_hash
      engine.plugin_runtime.versions.list(name).find { |version| version.loaded? && version.code_hash != running }&.code_hash
    end

    # Each form either opens a card or is refused; nothing parks without an Allow.
    def every_form(engine, name, work)
      %i[from installed back to out].map do |form|
        before = asked.size
        args = { from: (work if form == :from), back: form == :back, out: form == :out,
                 to: (ran_before(engine, name) || "ab" if form == :to) }
        answer = seat(engine).call(bundle: name, **args.compact)
        expect(engine.plugin_runtime.waiting?).to be(false), "#{name} #{form} parked without an Allow: #{answer}"
        [form, asked.size > before ? :card : :refused]
      end.to_h
    end

    it "declines a running no_reload plugin before asking for a card" do
      source = <<~RUBY
        class Plugin
          def register(chi)
            chi.command("/capstone", "cap") { |_args, _ctx| "cap" }
            chi.no_reload("it owns a live connection")
          end
        end
      RUBY
      install("capstone", source)
      engine = build_engine

      answer = seat(engine).call(bundle: "capstone")

      expect(answer).to eq('capstone can\'t be reloaded on the fly: it says "it owns a live connection". ' \
                           "Restart the session to load a new version. Nothing changed.")
      expect(asked).to be_empty
      expect(engine.plugin_runtime.waiting?).to be(false)
    end

    it "reports a turn-end check refusal and keeps the approved version available" do
      $reload_refuse = false
      source = <<~RUBY
        class Plugin
          def register(chi)
            chi.command("/probe", "probe") { |_args, _ctx| "old" }
            chi.on_reload do |_change, _ctx|
              raise Samagotchi::Plugin::ReloadRefused, "the current operation is busy" if $reload_refuse
            end
          end
        end
      RUBY
      install("probe", source)
      engine = build_engine
      answers << :allow
      new_source = version("next")
      approved = seat(engine).call(bundle: "probe", from: folder("probe", new_source))
      expect(approved).to start_with("approved: probe@")

      running = engine.plugin_runtime.record("probe")
      waiting = engine.plugin_runtime.take_waiting.fetch(0)
      $reload_refuse = true
      output, status, = Samagotchi::ReloadCommand.new(engine: engine).run(
        waiting.line.delete_prefix("/reload "), confirm: true, user_ui: true, asked_by: :agent
      )

      expect([status, output]).to eq([:error, "probe refused the reload: the current operation is busy. Nothing changed."])
      expect(engine.plugin_runtime.record("probe")).to equal(running)
      version = engine.plugin_runtime.versions.matching("probe", code_hash(new_source)).first
      expect([version.loaded?, version.files.nil?, version.refused]).to eq([false, false, nil])
    ensure
      engine&.plugin_runtime&.release(waiting) if waiting
      $reload_refuse = false
    end

    it "for a test bundle, an installed one, a --dev one and a plugin uninstalled since" do
      install("capstone", version("cap"))
      install("devbox", version("dev"), dev: true)
      install("gone", version("gone"))
      engine = build_engine
      uninstall("gone")
      # A test bundle that ran (a person's trial), then a second version kept.
      person(engine, "/reload probe --from #{folder("probe", version("one"))}")
      person(engine, "/reload probe --from #{folder("probe", version("two"), dir: File.join(tmpdir, "w2"))}")
      person(engine, "/reload capstone --from #{folder("capstone", version("cap2"))}")

      probe = every_form(engine, "probe", folder("probe", version("three"), dir: File.join(tmpdir, "w3")))
      expect(probe).to eq(from: :card, installed: :refused, back: :card, to: :card, out: :card)
      cap = every_form(engine, "capstone", folder("capstone", version("cap3"), dir: File.join(tmpdir, "c3")))
      expect(cap).to eq(from: :card, installed: :card, back: :card, to: :card, out: :refused)
      dev = every_form(engine, "devbox", folder("devbox", version("dev2")))
      expect(dev.values_at(:from, :out)).to eq(%i[card refused])
      gone = every_form(engine, "gone", folder("gone", version("gone2")))
      expect(gone).to eq(from: :refused, installed: :refused, back: :refused, to: :refused, out: :card)
      expect(asked.map(&:rule).uniq).to eq(["plugin-switch"])
    end

    it "asks for a --dev bundle's edited folder in the plain form (the installed version)" do
      src = install("devbox", version("dev"), dev: true)
      engine = build_engine
      File.write(File.join(src, "plugin.rb"), version("dev2"))
      File.write(File.join(src, "manifest.yml"), manifest("devbox", version("dev2")))
      answers << :allow

      expect(seat(engine).call(bundle: "devbox")).to eq("approved: devbox@#{code_hash(version("dev2"))[0, 8]} loads when this turn ends")
      expect(asked.last.targets.command).to eq("devbox (the installed version)")
    end

    it "case 1: a folder asked and denied, the same bytes installed, the plain form allowed, uninstalled: out and back ask" do
      install("dummy", version("dummy"))
      source = version("cap")
      work = folder("capper", source)
      engine = build_engine
      seat(engine).call(bundle: "capper", from: work) # denied: kept as :folder
      install("capper", source)
      answers << :allow
      expect(seat(engine).call(bundle: "capper")).to start_with("approved: capper@")
      waiting = engine.plugin_runtime.take_waiting.first
      expect(person(engine, waiting.line)).to include("capper@")
      engine.plugin_runtime.release(waiting)
      person(engine, "/reload capper --from #{folder("capper", version("cap2"), dir: File.join(tmpdir, "w2"))}")
      uninstall("capper")

      cards = asked.size
      seat(engine).call(bundle: "capper", out: true)
      expect(asked.size).to eq(cards + 1)
      seat(engine).call(bundle: "capper", back: true)
      expect(asked.size).to eq(cards + 2)
      expect(asked.last.targets.command).to eq("capper back to #{code_hash(source)[0, 8]}")
      expect(engine.plugin_runtime.waiting?).to be false
      expect(engine.plugin_runtime.record("capper")).not_to be_nil
    end

    it "case 2: a trial a person loaded, the same bytes installed (already running), uninstalled: out asks" do
      install("dummy", version("dummy"))
      source = version("cap")
      engine = build_engine
      person(engine, "/reload capper --from #{folder("capper", source)}")
      install("capper", source)
      expect(person(engine, "/reload capper")).to include("already running what is on disk")
      uninstall("capper")

      seat(engine).call(bundle: "capper", out: true)
      expect(asked.size).to eq(1)
      expect(asked.first.targets.command).to eq("capper out")
      expect(engine.plugin_runtime.waiting?).to be false
    end

    it "a start plugin uninstalled since: out asks (its words), and after a Deny it still runs" do
      install("capstone", version("cap"))
      engine = build_engine
      uninstall("capstone")

      answer = seat(engine).call(bundle: "capstone", out: true)
      expect(asked.first.reason).to start_with("takes capstone out of this session (uninstalled since it started); " \
                                               "capstone@#{code_hash(version("cap"))[0, 8]} runs now")
      expect(answer).to start_with("The user declined")
      expect(engine.plugin_runtime.record("capstone")).not_to be_nil
    end

    it "a bundle installed since that has not loaded: the plain form asks and parks; back and to are refused; from gets not_at_start's words" do
      engine = build_engine
      install("later", version("later"))
      expect(seat(engine).call(bundle: "later", back: true)).to eq(
        "later was installed after this session started: plugin_reload(bundle: \"later\") loads the installed version"
      )
      expect(seat(engine).call(bundle: "later", to: "ab")).to include("plugin_reload(bundle: \"later\")")
      expect(seat(engine).call(bundle: "later", from: folder("later", version("x")))).to include("plugin_reload(bundle: \"later\")")
      expect(asked).to eq([])

      answers << :allow
      expect(seat(engine).call(bundle: "later")).to eq("approved: later@#{code_hash(version("later"))[0, 8]} loads when this turn ends")
      expect(asked.first.targets.command).to eq("later (the installed version)")
      expect(engine.plugin_runtime.waiting("later").code_hash).to eq(code_hash(version("later")))
    end

    it "an installed bundle's back asks and parks the hash back meant" do
      install("capstone", version("cap"))
      engine = build_engine
      person(engine, "/reload capstone --from #{folder("capstone", version("cap2"))}")
      answers << :allow
      answer = seat(engine).call(bundle: "capstone", back: true)
      start = code_hash(version("cap"))
      expect(answer).to eq("approved: capstone goes back to #{start[0, 8]} when this turn ends")
      expect(asked.first.reason).to start_with("goes back to capstone@#{start[0, 8]} (the version this worker started on; ran here before)")
      expect(asked.first.targets.command).to eq("capstone back to #{start[0, 8]}")
      expect(engine.plugin_runtime.waiting("capstone").line).to eq("/reload capstone --to #{start} --yes")
    end
  end

  describe "the card through the real GuardrailWiring" do
    let(:questions) { [] }

    def wired(engine, session: nil)
      wiring = engine.instance_variable_get(:@guardrail_wiring)
      wiring.interface = :worker
      wiring.instance_variable_set(:@ask, lambda { |payload|
        questions << payload
        Samagotchi::QuestionAnswer.new(id: "q#{questions.size}", selected: ["Allow once"], selected_indices: [0])
      })
      seat(engine, session: session, approve: ->(verdict, turn) { wiring.request_approval(verdict, turn) })
    end

    it "opens with guardrails disabled, user_only, its second line never empty, and asks again each time" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.enabled").and_return(false)
      engine = build_engine
      work = folder("probe", version("one"))

      wired(engine).call(bundle: "probe", from: work)
      wired(engine).call(bundle: "probe", from: work)

      expect(questions.size).to eq(2)
      payload = questions.first
      expect(payload[:user_only]).to be true
      expect(payload[:options]).to eq(["Allow once", "Deny"])
      expect(payload[:question].lines.first.strip).to eq("plugin_reload: probe from #{File.realpath(work)}")
      expect(payload[:question]).to include("(rule plugin-switch, chi)")
    end

    it "names the session's folder and its repo on the card's second line" do
      repo = File.join(tmpdir, "repo")
      FileUtils.mkdir_p(repo)
      system("git", "init", "-q", repo, exception: true)
      session = instance_double(Samagotchi::Session, working_directory: repo, delegate?: false)
      engine = build_engine

      wired(engine, session: session).call(bundle: "probe", from: folder("probe", version("one")))

      expect(questions.first[:question].lines[1].strip).to start_with("in #{repo} (repo repo")
    end
  end

  it "says on the card and in the agent's copy that the code may add prompt text" do
    expect([described_class::RIGHTS, described_class::AGENT_RIGHTS]).to all(include("may add prompt text"))
  end

  it "tells the card what the code may do, without the invited-people clause when the version registers no audience" do
    engine = build_engine
    seat(engine).call(bundle: "probe", from: folder("probe", version("one")))
    expect(asked.first.reason).to include("may add prompt text, change this session's tools, or start its services and setup tasks")
    expect(asked.first.reason).not_to include("invited people")
    expect(described_class::RIGHTS).not_to include("invited people")
    expect(described_class::AGENT_RIGHTS).not_to include("invited people")
  end

  it "adds the invited-people clause for a paren-less chi.audience call" do
    engine = build_engine
    seat(engine).call(bundle: "probe", from: folder("probe", tableless_audience_source("one")))
    expect(asked.first.reason).to include("or change what invited people see")
    expect(asked.first.reason).to end_with(described_class::RIGHTS_AUDIENCE)
  end

  it "does not add the clause for a code that only reads audience_declarations" do
    engine = build_engine
    seat(engine).call(bundle: "probe", from: folder("probe", declarations_source("one")))
    expect(asked.first.reason).not_to include("invited people")
    expect(asked.first.reason).to end_with(described_class::RIGHTS)
  end

  it "adds the invited-people clause when the version being loaded registers an audience" do
    engine = build_engine
    seat(engine).call(bundle: "probe", from: folder("probe", audience_source("one")))
    expect(asked.first.reason).to include("may add prompt text, change this session's tools, start its services and setup tasks, or change what invited people see")
    expect(asked.first.reason).to end_with(described_class::RIGHTS_AUDIENCE)
    expect(described_class::AGENT_RIGHTS_AUDIENCE).to include("the user's rights")
  end

  it "a Deny of a version that registers an audience answers with the user's rights, with the invited-people clause" do
    engine = build_engine
    answer = seat(engine).call(bundle: "probe", from: folder("probe", audience_source("one")))
    expect(answer).to start_with("The user declined this call.")
    expect(answer).to include(described_class::AGENT_RIGHTS_AUDIENCE)
    expect(answer).to include("the user's rights")
    expect(answer).not_to include("your rights")
    expect(asked.first.reason).to end_with(described_class::RIGHTS_AUDIENCE)
  end

  it "a Deny of a plain version answers with the user's rights, without the invited-people clause" do
    engine = build_engine
    answer = seat(engine).call(bundle: "probe", from: folder("probe", version("one")))
    expect(answer).to include(described_class::AGENT_RIGHTS)
    expect(answer).not_to include("invited people")
    expect(asked.first.reason).to end_with(described_class::RIGHTS)
  end

  it "the agent card's rights sentence names services and setup tasks" do
    expect([described_class::RIGHTS, described_class::AGENT_RIGHTS]).to all(include("start its services and setup tasks"))
  end

  describe "the card for a bundle out of the session" do
    let(:sentence) { "It stays in this session, after a restart too." }

    it "says the bundle stays in this session, after a restart too" do
      install("probe", version("one"))
      engine = Samagotchi::Engine.new(client: client, bundles: Samagotchi::SessionBundles.new(["probe"]))
      answers << :allow
      seat(engine).call(bundle: "probe")

      expect(asked.last.reason).to include(sentence)
    end

    it "does not add the sentence to any other card" do
      install("probe", version("one"))
      engine = build_engine
      install("later", version("later"))
      answers << :allow
      seat(engine).call(bundle: "later")
      expect(asked.last.reason).not_to include(sentence)

      answers << :allow
      seat(engine).call(bundle: "trial", from: folder("trial", version("trial")))
      expect(asked.last.reason).not_to include(sentence)
    end
  end

  describe "the cache cost sentence on the card" do
    def reader(history: true, tokens: 182_000, cached: 176_000, price: nil)
      -> { { history: history, tokens: tokens, cached: cached, price: price } }
    end

    it "adds the sentence when the session has a model reply, before the rights sentence" do
      engine = build_engine
      seat(engine, cache_reader: reader).call(bundle: "probe", from: folder("probe", version("one")))

      expect(asked.first.reason).to include("If its tools or prompt text change, the next turn reads the whole conversation again " \
                                             "(about 182k tokens, 176k of them cached now).")
      expect(asked.first.reason).to end_with(described_class::RIGHTS)
    end

    it "adds the effective model's price when one is configured" do
      engine = build_engine
      price = Samagotchi::ModelPrice.new(input: 2.6, cache_read: 2.6, cache_write: 2.6, output: 10.0)
      seat(engine, cache_reader: reader(price: price)).call(bundle: "probe", from: folder("probe", version("one")))

      expect(asked.first.reason).to include("(about 182k tokens, 176k of them cached now, ≈$0.47)")
    end

    it "leaves the parenthesis at today's words when nothing is known" do
      engine = build_engine
      seat(engine, cache_reader: reader(tokens: nil, cached: nil)).call(bundle: "probe", from: folder("probe", version("one")))

      expect(asked.first.reason).to include("If its tools or prompt text change, the next turn reads the whole conversation again.")
      expect(asked.first.reason).not_to include("cached", "$", "about")
    end

    it "says nothing when the session has no model reply" do
      engine = build_engine
      seat(engine, cache_reader: reader(history: false)).call(bundle: "probe", from: folder("probe", version("one")))

      expect(asked.first.reason).not_to include("reads the whole conversation again", "cached", "$", "about")
    end

    it "reads the cache facts once, not per use" do
      engine = build_engine
      reads = 0
      reader = -> { reads += 1; { history: true, tokens: 182_000, cached: 176_000, price: nil } }
      seat(engine, cache_reader: reader).call(bundle: "probe", from: folder("probe", version("one")))

      expect(reads).to eq(1)
    end

    it "keeps the sentence on the Deny answer, with only the rights sentence swapped" do
      engine = build_engine
      answer = seat(engine, cache_reader: reader).call(bundle: "probe", from: folder("probe", version("one")))

      expect(answer).to include("If its tools or prompt text change, the next turn reads the whole conversation again " \
                                "(about 182k tokens, 176k of them cached now).")
      expect(answer).to include(described_class::AGENT_RIGHTS)
      expect(answer).not_to include("your rights")
      expect(asked.first.reason).to end_with(described_class::RIGHTS)
    end

    it "keeps the cost sentence on the card for a version that registers an audience" do
      engine = build_engine
      seat(engine, cache_reader: reader).call(bundle: "probe", from: folder("probe", audience_source("one")))

      expect(asked.first.reason).to include("(about 182k tokens, 176k of them cached now)")
      expect(asked.first.reason).to end_with(described_class::RIGHTS_AUDIENCE)
    end
  end

  it "the agent's plugin_reload ask that the user declines starts no service" do
    log = File.join(tmpdir, "service-started")
    source = <<~RUBY
      class Plugin
        def register(chi)
          chi.service(:probe, eager: true) do
            File.write(#{log.inspect}, "started")
          end
        end
      end
    RUBY
    engine = build_engine
    answer = seat(engine).call(bundle: "probe", from: folder("probe", source))

    expect(answer).to start_with("The user declined this call.")
    expect(File.exist?(log)).to be(false)
    expect(engine.instance_variable_get(:@services).to_a).to be_empty
  end
end
