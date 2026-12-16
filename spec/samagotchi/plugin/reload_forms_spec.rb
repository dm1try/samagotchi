# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "json"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Hot reload B2 in a real Engine: /reload's forms (--from, --back, --to,
# --save, the lists), the marks with the ways back, and the question's one
# apply line.
RSpec.describe "Plugin reload forms (/reload NAME --from/--back/--to/--save/--list)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-forms-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:loader) { Samagotchi::Plugin::Loader }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A plugin of version +word+: a command, a tool, a before_turn hook that
  # marks the event (+raises+: raises instead), and +extra+ in #register.
  def version(word, tool: "spikey_ping", raises: false, extra: "")
    hook = raises ? "raise 'boom #{word}'" : "(event[:marks] ||= []) << '#{word}'"
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/spikey", "spikey") { |_args, _ctx| "spikey #{word}" }
          chi.tool(#{tool.inspect}, "ping", params: { text: { type: "string" } }) { |_args, _ctx| "pong #{word}" }
          chi.on(:before_turn) { |event| #{hook} }
          #{extra}
        end
      end
    RUBY
  end

  def manifest(name, source, required: false, extra: {})
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    YAML.dump({ "name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin }.merge(extra))
  end

  # A bundle folder holding +source+ (a trial's, or an install's source).
  def folder(path, name, source, required: false, extra: {})
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    File.write(File.join(path, "manifest.yml"), manifest(name, source, required: required, extra: extra))
    path
  end

  def install(name, source, dev: false)
    src = folder(File.join(tmpdir, "src-#{name}"), name, source)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def build_engine = Samagotchi::Engine.new(client: client)

  def reload(engine, line, user_ui: true)
    output, status, changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: user_ui)
    { output: output, status: status, changed: changed, confirm: ask }
  end

  def fire(engine)
    event = {}
    engine.instance_variable_get(:@hooks).fire(:before_turn, event)
    event[:marks]
  end

  def command(engine) = engine.command_registry.lookup("/spikey").handler.call("")

  def code_hash(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")

  def short(source) = code_hash(source)[0, 8]

  def loads(name) = loader.namespace_for(name).constants.grep(/\APluginLoad/)

  def work = File.join(tmpdir, "work")

  describe "the owner's case: installed, trial A, trial B fails, --back, a refused trial, the installed one" do
    it "goes back to A with the folder gone, refuses C with its file and line, and plain /reload loads the installed one" do
      install("spikey", version("v0"))
      engine = build_engine
      folder(work, "spikey", version("A"))

      a = reload(engine, "spikey --from #{work}")
      expect(a[:output]).to start_with("spikey@#{short(version("A"))}, a trial from #{work}; was #{short(version("v0"))}, " \
                                       "the version this worker started on, 1 command, 1 tool, 1 hook. From the next turn on.")
      expect(command(engine)).to eq("spikey A")

      folder(work, "spikey", version("B", raises: true))
      expect(reload(engine, "spikey --from #{work}")[:output]).to start_with("spikey@#{short(version("B", raises: true))}, a trial")
      routes = engine.instance_variable_get(:@hook_routes)
      fire(engine)
      line = routes.hook_failures_message
      expect(line).to include("before_turn hook failed (RuntimeError: boom B)")
      expect(line).to end_with("spikey@#{short(version("B", raises: true))} is marked failed: `/reload spikey --back` loads " \
                               "#{short(version("A"))}; `/reload spikey` loads the installed one")
      expect(engine.plugin_runtime.versions.running("spikey").failure.error).to eq("RuntimeError: boom B")

      FileUtils.rm_rf(work)
      back = reload(engine, "spikey --back")
      expect(back[:output]).to start_with("spikey@#{short(version("A"))} again (a trial from #{work}); " \
                                          "was #{short(version("B", raises: true))}, a trial from #{work}")
      expect(back[:changed]).to include(:plugin_warnings)
      expect([command(engine), fire(engine)]).to eq(["spikey A", ["A"]])

      folder(work, "spikey", "class Plugin\n  def register(chi\nend\n")
      refused = reload(engine, "spikey --from #{work}")
      expect(refused[:status]).to eq(:error)
      expect(refused[:output]).to match(%r{\Aspikey not reloaded: SyntaxError: .*\(#{Regexp.escape(File.realpath(work))}/plugin.rb:\d+\); still running #{short(version("A"))}\z})
      expect(command(engine)).to eq("spikey A")
      expect(reload(engine, "spikey --list")[:output]).to include("refused (SyntaxError")

      plain = reload(engine, "spikey")
      expect(plain[:output]).to start_with("spikey reloaded: #{short(version("A"))} → #{short(version("v0"))}")
      expect(command(engine)).to eq("spikey v0")
    end

    it "goes back past a refused trial to the version before the running one" do
      install("spikey", version("v0"))
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      folder(work, "spikey", "class Plugin\n  def register(chi\nend\n")
      expect(reload(engine, "spikey --from #{work}")[:status]).to eq(:error)

      expect(reload(engine, "spikey --back")[:output]).to start_with("spikey@#{short(version("v0"))} again " \
                                                                      "(the version this worker started on)")
    end

    it "says there is no earlier good version, and the ways that are left" do
      install("spikey", version("v0"))
      engine = build_engine
      expect(reload(engine, "spikey --back")).to include(
        status: :error, output: "this worker has no earlier good version of spikey: `/reload spikey` loads the installed one, " \
                                "`/reload spikey --from PATH` tries a folder"
      )
    end

    it "adds nothing to a hook's line in a session that never reloaded" do
      install("spikey", version("v0", raises: true))
      engine = build_engine
      fire(engine)
      expect(engine.instance_variable_get(:@hook_routes).hook_failures_message)
        .to eq("plugin.rb (bundle spikey) before_turn hook failed (RuntimeError: boom v0): it's skipped, and only the log has its next failures")
    end

    it "says the ways back once for a version with two failing hooks, one line per hook" do
      install("spikey", version("v0"))
      engine = build_engine
      two = version("T", raises: true, extra: "chi.on(:after_turn) { |_e| raise 'after boom' }")
      reload(engine, "spikey --from #{folder(work, "spikey", two)}")
      fire(engine)
      engine.instance_variable_get(:@hooks).fire(:after_turn, {})
      message = engine.instance_variable_get(:@hook_routes).hook_failures_message
      expect(message.scan("hook failed").size).to eq(2)
      expect(message.scan("is marked failed").size).to eq(1)
    end
  end

  describe "a test bundle's reload signal" do
    it "refuses once in the running check, then allows a later folder version" do
      $reload_refuse = true
      engine = build_engine
      first = version("first", extra: <<~RUBY)
        chi.on_reload do |_change, _ctx|
          raise Samagotchi::Plugin::ReloadRefused, "the current operation is busy" if $reload_refuse
        end
      RUBY
      second = version("second")
      first_folder = folder(work, "probe", first)
      second_folder = folder(File.join(tmpdir, "second"), "probe", second)
      expect(reload(engine, "probe --from #{first_folder}")[:status]).to eq(:ok)
      running = engine.plugin_runtime.record("probe")

      refused = reload(engine, "probe --from #{second_folder}")
      expect(refused[:output]).to eq("probe refused the reload: the current operation is busy. Nothing changed.")
      expect(engine.plugin_runtime.record("probe")).to equal(running)

      $reload_refuse = false
      allowed = reload(engine, "probe --from #{second_folder}")
      expect(allowed[:status]).to eq(:ok)
      expect(engine.plugin_runtime.record("probe").code_hash).to eq(code_hash(second))
    ensure
      $reload_refuse = false
    end

    it "loads its first no_reload version, refuses another version, then lets the user take it out" do
      $reload_out_changes = []
      engine = build_engine
      first = version("first", extra: <<~RUBY)
        chi.no_reload("its protocol cannot change in this session")
        chi.on_reload { |change, _ctx| $reload_out_changes << [change.to, change.form, change.by] }
      RUBY
      second = version("second")

      loaded = reload(engine, "probe --from #{folder(work, "probe", first)}")

      expect(loaded[:status]).to eq(:ok)
      expect(engine.plugin_runtime.record("probe").no_reload).to eq("its protocol cannot change in this session")
      expect(reload(engine, "probe")[:output])
        .to eq('probe can\'t be reloaded on the fly: it says "its protocol cannot change in this session". ' \
              "Restart the session to load a new version. Nothing changed.")
      expect(reload(engine, "probe --from #{folder(File.join(tmpdir, "second"), "probe", second)}")[:output])
        .to include("can't be reloaded on the fly")

      taken_out = reload(engine, "probe --out")
      expect(taken_out[:status]).to eq(:ok)
      expect(engine.plugin_runtime.record("probe")).to be_nil
      expect(engine.command_registry.lookup("/spikey")).to be_nil
      expect($reload_out_changes).to eq([[nil, :out, :user]])
    end

    it "builds a replacement that says no_reload, discards it before the cache question" do
      first = version("first")
      second = version("second", tool: "different_ping",
                                extra: 'chi.no_reload("the protocol cannot change in this session")')
      engine = build_engine
      first_folder = folder(work, "probe", first)
      second_folder = folder(File.join(tmpdir, "second"), "probe", second)
      expect(reload(engine, "probe --from #{first_folder}")[:status]).to eq(:ok)
      running = engine.plugin_runtime.record("probe")
      before = Samagotchi::Plugin::Loader.namespace_for("probe").constants.grep(/\APluginLoad/)
      expect(Samagotchi::Plugin::Loader).to receive(:build).and_call_original
      expect(Samagotchi::CacheConfirm).not_to receive(:ask)

      answer = reload(engine, "probe --from #{second_folder}")

      expect(answer[:output]).to include("version in #{second_folder}", "the protocol cannot change")
      expect(engine.plugin_runtime.record("probe")).to equal(running)
      expect(Samagotchi::Plugin::Loader.namespace_for("probe").constants.grep(/\APluginLoad/)).to eq(before)
    end

    it "declines every reload form for an installed plugin that says no_reload" do
      source = version("locked", extra: 'chi.no_reload("restart to change its protocol")')
      install("locked", source)
      engine = build_engine
      lines = [
        "locked",
        "locked --from #{folder(File.join(tmpdir, "locked-trial"), "locked", version("trial"))}",
        "locked --back",
        "locked --to deadbeef"
      ]

      lines.each do |line|
        expect(reload(engine, line)[:output]).to eq(
          "locked can't be reloaded on the fly: it says \"restart to change its protocol\". " \
          "Restart the session to load a new version. Nothing changed."
        )
      end
      expect(reload(engine, "locked --out")[:output])
        .to eq("locked is installed: chi bundle uninstall locked, then restart the session")
    end
  end

  describe "a --dev bundle" do
    it "goes back to v2 while the linked folder holds v3, and loads the start version with --to" do
      src = install("spikey", version("v1"), dev: true)
      engine = build_engine
      folder(src, "spikey", version("v2"))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      folder(src, "spikey", version("v3", raises: true))
      expect(reload(engine, "spikey")[:status]).to eq(:ok)
      fire(engine)

      expect(reload(engine, "spikey --back")[:output]).to start_with("spikey@#{short(version("v2"))} again " \
                                                                      "(the installed one (linked from #{src}))")
      expect(command(engine)).to eq("spikey v2")
      expect(File.read(File.join(src, "plugin.rb"))).to eq(version("v3", raises: true))

      expect(reload(engine, "spikey --to #{short(version("v1"))}")[:output])
        .to start_with("spikey@#{short(version("v1"))} again (the version this worker started on)")
      expect(command(engine)).to eq("spikey v1")
    end

    it "lists the running hash and the other hash on disk during a trial of an edited dev bundle" do
      src = install("spikey", version("v1"), dev: true)
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      folder(src, "spikey", version("v2"))

      list = reload(engine, "")
      expect(list[:output]).to eq("the plugins in this worker (`/reload NAME --list` shows one's kept versions):\n" \
                                  "- spikey@#{short(version("A"))}, a trial from #{work}; on disk #{short(version("v2"))}")
    end

    it "tries its linked folder itself, refuses the installed place" do
      src = install("spikey", version("v1"), dev: true)
      engine = build_engine
      folder(src, "spikey", version("v2"))
      expect(reload(engine, "spikey --from #{src}")[:output]).to start_with("spikey@#{short(version("v2"))}, a trial from #{src}")

      installed = Samagotchi::InstalledBundles::Dir.new(name: "spikey").instance_variable_get(:@bundle_dir)
      expect(reload(engine, "spikey --from #{installed}")[:output])
        .to eq("spikey not tried: #{installed} is the installed copy: `/reload spikey` loads it; still running #{short(version("v2"))}")
    end
  end

  describe "--save" do
    it "names the files it wrote when a write fails half way" do
      install("spikey", version("v0"))
      engine = build_engine
      out = File.join(tmpdir, "saved-partly")
      allow(File).to receive(:write).and_call_original
      allow(File).to receive(:write).with(File.join(out, "reload-version.txt"), anything).and_raise(Errno::ENOSPC)
      expect(reload(engine, "spikey --save #{out}")[:output])
        .to eq("partly written: plugin.rb (then No space left on device); remove the folder #{out} and try again")

      allow(File).to receive(:binwrite).and_raise(Errno::EACCES)
      expect(reload(engine, "spikey --save #{File.join(tmpdir, "saved-none")}")[:output])
        .to eq("not written: Permission denied")
    end

    it "writes a kept version's exact files after the folder moved on, and the copy back is already running" do
      install("spikey", version("v0"))
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      reload(engine, "spikey --from #{folder(work, "spikey", version("B"))}")
      saved = File.join(tmpdir, "saved A")

      answer = reload(engine, "spikey --to #{short(version("A"))} --save #{saved}")
      expect(answer).to include(status: :ok)
      expect(answer[:output]).to start_with("wrote spikey@#{short(version("A"))} to #{saved}: 1 file and reload-version.txt.")
      expect(Dir.children(saved).sort).to eq(%w[plugin.rb reload-version.txt])
      expect(File.binread(File.join(saved, "plugin.rb"))).to eq(version("A"))
      expect(File.read(File.join(saved, "reload-version.txt"))).to start_with("spikey@#{code_hash(version("A"))}\nfrom: a trial from #{work}")

      reload(engine, "spikey --back")
      FileUtils.cp(File.join(saved, "plugin.rb"), File.join(work, "plugin.rb"))
      expect(reload(engine, "spikey --from #{work}")[:output])
        .to eq("spikey: already running that version (#{short(version("A"))}, a trial from #{work})")
    end

    it "refuses a folder that isn't empty, a missing parent, chi's own folders, and a flag after the path, making nothing" do
      install("spikey", version("v0"))
      engine = build_engine
      full = File.join(tmpdir, "full")
      FileUtils.mkdir_p(full)
      File.write(File.join(full, "x"), "")

      expect(reload(engine, "spikey --save #{full}")[:output]).to eq("not written: #{full} is not empty")
      expect(reload(engine, "spikey --save #{tmpdir}/no/such")[:output]).to start_with("not written: the folder #{tmpdir}/no doesn't exist")
      inside = File.join(Samagotchi::ConfigFile.config_dir, "saved")
      expect(reload(engine, "spikey --save #{inside}")[:output]).to eq("not written: #{inside} is inside one of chi's own folders")
      expect(File.exist?(inside)).to be false
      flagged = File.join(tmpdir, "flagged")
      expect(reload(engine, "spikey --save #{flagged} --to abcd")[:output])
        .to eq("not done: flags go before the path; a path is the last thing on the line")
      expect(Dir.glob("#{tmpdir}/flagged*")).to be_empty
    end

    it "refuses a kept file name that isn't a plugin file name, writing nothing" do
      install("spikey", version("v0"))
      engine = build_engine
      versions = engine.plugin_runtime.versions
      running = versions.running("spikey")
      bad = running.with(files: [Samagotchi::Plugin::KeptFile.new(name: "../evil.rb", path: "/x", bytes: "".b)])
      versions.instance_variable_get(:@versions)["spikey"][running.code_hash] = bad
      target = File.join(tmpdir, "out")

      expect(reload(engine, "spikey --save #{target}")[:output]).to eq("not written: ../evil.rb is not a plugin file name")
      expect(File.exist?(target)).to be false
    end
  end

  describe "the path rules" do
    it "loads a path with two spaces and a folder named -y as typed, and ~/x from the home folder" do
      install("spikey", version("v0"))
      engine = build_engine
      odd = folder(File.join(tmpdir, "a  b", "-y"), "spikey", version("A"))
      expect(reload(engine, "spikey --from #{odd}")[:output]).to start_with("spikey@#{short(version("A"))}, a trial from #{odd};")

      home = File.join(tmpdir, "home")
      folder(File.join(home, "x"), "spikey", version("H"))
      with_env("HOME" => home) do
        expect(reload(engine, "spikey --from ~/x")[:output]).to start_with("spikey@#{short(version("H"))}, a trial from #{home}/x;")
      end
    end

    it "takes a relative path from the session's working folder, and refuses it when that folder is gone" do
      install("spikey", version("v0"))
      engine = build_engine
      folder(File.join(tmpdir, "proj", "rel"), "spikey", version("R"))
      session = instance_double(Samagotchi::Session, id: "abcdef123", working_directory: File.join(tmpdir, "proj"),
                                toolkit: nil)
      allow(engine).to receive(:session).and_return(session)
      expect(reload(engine, "spikey --from rel")[:output]).to start_with("spikey@#{short(version("R"))}, a trial from #{tmpdir}/proj/rel;")

      allow(session).to receive(:working_directory).and_return(File.join(tmpdir, "gone"))
      expect(reload(engine, "spikey --from rel")[:output]).to start_with("not done: the session's working folder")
    end

    it "refuses a newline in the path, a --to that isn't hex, and --yes away from --to" do
      install("spikey", version("v0"))
      engine = build_engine
      expect(reload(engine, "spikey --from /tmp/a\nb")[:output]).to start_with("not done: a path is the last thing on the line, on one line")
      expect(reload(engine, "spikey --to xyz")[:output]).to start_with("--to takes the first letters of a kept version's hash")
      expect(reload(engine, "spikey --back --yes")[:output]).to eq("--yes goes only with --to HASH or --out (the line a question names)")
    end
  end

  describe "what a trial refuses" do
    it "says which of folder, manifest.yml and plugin: is missing, with the full path" do
      install("spikey", version("v0"))
      engine = build_engine
      running = short(version("v0"))
      expect(reload(engine, "spikey --from #{work}")[:output]).to eq("spikey not tried: there is no folder #{work}; still running #{running}")
      FileUtils.mkdir_p(work)
      expect(reload(engine, "spikey --from #{work}")[:output])
        .to eq("spikey not tried: the folder has no manifest.yml (#{work}/manifest.yml); still running #{running}")
      File.write(File.join(work, "manifest.yml"), YAML.dump("name" => "spikey", "version" => "1.0.0"))
      expect(reload(engine, "spikey --from #{work}")[:output]).to start_with("spikey not tried: its manifest.yml names no plugin")
    end

    it "refuses another bundle's folder, a bundle not installed, a link, a newer chi, and a guard, reading no plugin byte" do
      install("spikey", version("v0"))
      engine = build_engine
      allow(Samagotchi::Plugin::Source).to receive(:read).and_call_original

      expect(reload(engine, "spikey --from #{folder(File.join(tmpdir, "o"), "other", version("O"))}")[:output])
        .to start_with("spikey not tried: that folder is bundle other")
      expect(reload(engine, "nope --from #{work}")[:output])
        .to eq("nope not tried: there is no folder #{work}") # a test bundle's folder (plan J1), refused before any byte
      expect(reload(engine, "spikey --from #{folder(File.join(tmpdir, "new"), "spikey", version("N"), extra: { "requires_chi" => ">= 999.0" })}")[:output])
        .to start_with("spikey not tried: ").and include("999.0")
      expect(reload(engine, "spikey --from #{folder(File.join(tmpdir, "g"), "spikey", version("G"), required: true)}")[:output])
        .to start_with("spikey not tried: its folder's manifest.yml marks the plugin required: true (a guard)")
      expect(Samagotchi::Plugin::Source).not_to have_received(:read)

      linked = folder(File.join(tmpdir, "l"), "spikey", version("L"))
      File.write(File.join(tmpdir, "real.rb"), version("L"))
      FileUtils.rm_f(File.join(linked, "plugin.rb"))
      File.symlink(File.join(tmpdir, "real.rb"), File.join(linked, "plugin.rb"))
      expect(reload(engine, "spikey --from #{linked}")[:output])
        .to eq("spikey not tried: plugin plugin.rb is a symlink (not tried) (#{linked}); still running #{short(version("v0"))}")
    end

    it "is refused for a sender that isn't a person at a UI, reading no folder" do
      install("spikey", version("v0"))
      engine = build_engine
      allow(Samagotchi::Plugin::TrialFolder).to receive(:read).and_call_original
      expect(reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}", user_ui: false)[:output])
        .to eq(Samagotchi::ReloadCommand::REFUSED)
      expect(Samagotchi::Plugin::TrialFolder).not_to have_received(:read)
    end

    it "names the other manifest keys that differ: not part of the trial" do
      install("spikey", version("v0"))
      engine = build_engine
      folder(work, "spikey", version("A"), extra: { "settings" => { "level" => { "type" => "string" } } })
      expect(reload(engine, "spikey --from #{work}")[:output])
        .to include("Its folder's manifest.yml also differs in settings: not part of the trial")
    end

    it "does not name folder manifest differences in an --out question" do
      command = Samagotchi::ReloadCommand.new(engine: nil)
      outcome = Samagotchi::Plugin::Reload::Outcome.new(
        kind: :confirm,
        bundle: "spikey",
        running: "a1b2c3d4",
        tools: Samagotchi::Plugin::Reload::ToolChange.new(added: [], removed: ["spikey_ping"], changed: []),
        differs: ["settings"]
      )
      line = Samagotchi::ReloadCommand::Line.parse("spikey --out")

      expect(command.send(:change_line, outcome, line)).to eq("Taking spikey out (a1b2c3d4) drops spikey_ping.")
    end

    it "loads a plugin that failed at the start as a trial; --back then has nothing to go to" do
      install("spikey", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      engine = build_engine
      answer = reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      expect(answer[:output]).to start_with("spikey@#{short(version("A"))}, a trial from #{work}; was not loaded (its failure line goes)")
      expect(reload(engine, "spikey --back")[:output]).to start_with("this worker has no earlier good version of spikey")
    end
  end

  describe "kept versions by hash" do
    it "says already running for the running hash, and none, several or dropped with the list" do
      install("spikey", version("v0"))
      engine = build_engine
      expect(reload(engine, "spikey --to #{short(version("v0"))}")[:output])
        .to eq("spikey: already running that version (#{short(version("v0"))}, the version this worker started on)")
      none = reload(engine, "spikey --to ffffffffff")
      expect(none[:output]).to start_with("no version of spikey this worker kept starts with ffffffffff\nspikey: 1 version kept")
      expect(none[:output]).to include("- #{short(version("v0"))} running, the version this worker started on, ran ")
    end

    it "still lists a running plugin whose install record no longer reads" do
      install("spikey", version("v0"))
      engine = build_engine
      File.write(File.join(Samagotchi::InstalledBundles.dir, "spikey", "manifest.json"), "{not json")

      expect(reload(engine, "")[:output]).to eq("the plugins in this worker (`/reload NAME --list` shows one's kept versions):\n" \
                                                "- spikey@#{short(version("v0"))}, the version this worker started on")
      expect(engine.plugin_runtime.state.first.reload).to include(can: false, why: "refused")
    end

    it "lists the same local times after a bare /reload read the state, away from UTC" do
      with_env("TZ" => "Asia/Tokyo") do
        install("spikey", version("v0"))
        engine = build_engine
        reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
        before = reload(engine, "spikey --list")[:output]
        reload(engine, "")
        expect(reload(engine, "spikey --list")[:output]).to eq(before)
        expect(before).to include("ran #{engine.plugin_runtime.versions.running("spikey").ran_at.localtime.strftime("%H:%M:%S")}")
      end
    end

    it "keeps the start, the running and --back's bytes after 25 failing trials, and lists the oldest as dropped" do
      install("spikey", version("v0"))
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      25.times do |i|
        reload(engine, "spikey --from #{folder(work, "spikey", version("F#{i}", raises: true))}")
        fire(engine)
      end

      expect(reload(engine, "spikey --back")[:output]).to start_with("spikey@#{short(version("A"))} again")
      list = reload(engine, "spikey --list")[:output]
      expect(list).to include("#{short(version("F0", raises: true))} loaded, failed (plugin.rb (bundle spikey) before_turn hook: " \
                              "RuntimeError: boom F0), its bytes dropped")
      expect(list.scan("its bytes dropped").size).to eq(5) # 25 failed trials beside the start (also --back's) and A: 20 keep theirs
      dropped = reload(engine, "spikey --to #{short(version("F0", raises: true))}")
      expect(dropped[:output]).to start_with("version #{short(version("F0", raises: true))} of spikey dropped its bytes")
    end

    it "keeps no class of an old load over 50 trials, half the same bytes again" do
      install("spikey", version("v0"))
      engine = build_engine
      50.times do |i|
        reload(engine, "spikey --from #{folder(work, "spikey", version("S#{i % 25}"))}")
        reload(engine, "spikey --back") if i.odd?
      end
      expect(loads("spikey").size).to eq(1)
      kept = engine.plugin_runtime.versions.list("spikey").reject(&:dropped?)
      expect(kept.size).to eq(23)
      expect(kept.map(&:at_start)).to include(true)
    end
  end

  describe "the start line" do
    let(:state) { File.join(tmpdir, "state") }

    # An Engine with a session folder (the trial file's place).
    def session_engine(id = "sess-forms")
      engine = build_engine
      engine.instance_variable_set(:@session, instance_double(Samagotchi::Session, id: id, working_directory: tmpdir,
                                                               toolkit: nil))
      engine.instance_variable_set(:@session_state_dir, state)
      engine
    end

    def trial_file(id = "sess-forms") = File.join(Samagotchi::Session.session_dir(id, state_dir: state), Samagotchi::Plugin::StartLines::FILE)

    it "keeps the trial file while a tried version runs, and a plain /reload's switch removes it" do
      install("spikey", version("v0"))
      engine = session_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      expect(JSON.parse(File.read(trial_file))).to eq("bundles" => { "spikey" => code_hash(version("A")) })
      reload(engine, "spikey --to #{short(version("A"))}")
      reload(engine, "spikey")
      expect(File.exist?(trial_file)).to be false
    end

    it "writes the trial only for a version that isn't the installed one now: --back to the start one after an upgrade does" do
      install("spikey", version("v0"))
      engine = session_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      reload(engine, "spikey --back")
      expect(File.exist?(trial_file)).to be false # v0, the installed one

      reload(engine, "spikey --to #{short(version("A"))}")
      install("spikey", version("v1"))
      reload(engine, "spikey --back")
      expect(engine.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v0")))
      expect(JSON.parse(File.read(trial_file))).to eq("bundles" => { "spikey" => code_hash(version("v0")) })
      reload(engine, "spikey --from #{folder(File.join(tmpdir, "copy"), "spikey", version("v1"))}")
      expect(File.exist?(trial_file)).to be false # the bytes the install holds now
    end

    it "says the line after --back to the start version of a --dev bundle whose folder moved on" do
      src = install("spikey", version("v1"), dev: true)
      engine = session_engine
      folder(src, "spikey", version("v2", raises: true))
      reload(engine, "spikey")
      fire(engine)
      reload(engine, "spikey --back")
      expect(command(engine)).to eq("spikey v1")

      later = session_engine
      expect(later.plugin_runtime.record("spikey").code_hash).to eq(code_hash(version("v2", raises: true)))
      expect(later.plugin_start_lines!(File.dirname(trial_file)))
        .to eq("spikey ran another version (#{short(version("v1"))}) until its worker left; this worker runs the installed " \
               "one (#{short(version("v2", raises: true))})")
    end

    it "is announced at the worker's start beside another bundle's load failure, each a kept plugins line" do
      install("spikey", version("v0"))
      install("broken", "class Plugin\n  def register(_chi) = raise('boom')\nend\n")
      reload(session_engine, "spikey --from #{folder(work, "spikey", version("A"))}")

      engine = session_engine
      allow(engine).to receive(:announce).and_call_original
      engine.announce_load_events!

      expect(engine).to have_received(:announce).with(hash_including(label: "plugins", message: /bundle broken/))
      expect(engine).to have_received(:announce)
        .with(hash_including(label: "plugins", message: /\Aspikey ran another version \(#{short(version("A"))}\)/))
      expect(engine.plugin_warning).to include("bundle broken").and include("spikey ran another version")
      expect(File.exist?(trial_file)).to be false
    end

    it "stands in plugin_warning after an \"already running\" /reload and another bundle's switch, and goes at its own first switch" do
      install("spikey", version("v0"))
      other_src = install("other", version("o1").gsub("spikey", "other"))
      first = session_engine
      reload(first, "spikey --from #{folder(work, "spikey", version("A"))}")

      engine = session_engine
      message = engine.plugin_start_lines!(File.dirname(trial_file))
      line = "spikey ran another version (#{short(version("A"))}) until its worker left; this worker runs the installed one " \
             "(#{short(version("v0"))})"
      expect(message).to eq(line)
      expect(File.exist?(trial_file)).to be false
      expect(engine.plugin_warning).to eq(line)

      expect(reload(engine, "spikey")).to include(output: "spikey: already running what is on disk (#{short(version("v0"))})", changed: [])
      expect(engine.plugin_warning).to eq(line)
      folder(other_src, "other", version("o2").gsub("spikey", "other"))
      Samagotchi::MemoryBundle::Installer.new(source: other_src, name: "other", scope: "system", strict: true, force: true).run
      expect(reload(engine, "other")[:changed]).not_to include(:plugin_warnings)
      expect(engine.plugin_warning).to eq(line)

      switched = reload(engine, "spikey --from #{folder(work, "spikey", version("B"))}")
      expect(switched[:changed]).to include(:plugin_warnings)
      expect(engine.plugin_warning).to be_nil
    end

    it "drops the start line inside the switch: a state read during it sees the new hash with no line left" do
      install("spikey", version("v0"))
      reload(session_engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      engine = session_engine
      engine.plugin_start_lines!(File.dirname(trial_file))
      runtime = engine.plugin_runtime
      expect(runtime.state.first.left).to eq(code_hash(version("A")))
      reader = nil
      allow(Samagotchi::Plugin::Swap).to receive(:call).and_wrap_original do |original, *args, **kwargs|
        result = original.call(*args, **kwargs)
        reader = Thread.new { runtime.state.first } # thread-ok: a spec's own thread, joined below
        result
      end

      expect(reload(engine, "spikey --from #{folder(work, "spikey", version("B"))}")[:changed]).to include(:plugin_warnings)
      expect(join!(reader, "the state reader").value).to have_attributes(code_hash: code_hash(version("B")), left: nil)
    end
  end

  describe "the question before a cache restart" do
    before { allow_any_instance_of(Samagotchi::Engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil) }

    it "asks for a trial that renames a tool; Apply loads the bytes the question named, not the folder's edit" do
      install("spikey", version("v0"))
      engine = build_engine
      renamed = version("A", tool: "spikey_pong")
      extra = { "settings" => { "level" => { "type" => "string" } } }
      asked = reload(engine, "spikey --from #{folder(work, "spikey", renamed, extra: extra)}")
      expect(asked[:output]).to start_with("spikey's version in #{work} (#{short(renamed)}) declares spikey_pong; drops spikey_ping.")
      expect(asked[:output]).to include("Its folder's manifest.yml also differs in settings: not part of the trial")
      expect(asked[:confirm].line).to eq("/reload spikey --to #{short(renamed)} --yes")
      expect(engine.published_tools["spikey_ping"]).not_to be_nil

      folder(work, "spikey", version("edited", tool: "spikey_pong"))
      reload(engine, asked[:confirm].line.delete_prefix("/reload "))
      expect(command(engine)).to eq("spikey A")
      expect(engine.published_tools["spikey_pong"]).not_to be_nil
    end

    it "asks again for --to HASH without --yes, and asks before going back to a version whose tools differ" do
      install("spikey", version("v0"))
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      renamed = version("B", tool: "spikey_pong")
      reload(engine, "spikey --from #{folder(work, "spikey", renamed)}")
      reload(engine, "spikey --to #{short(renamed)} --yes")
      expect(command(engine)).to eq("spikey B")

      back = reload(engine, "spikey --back")
      expect(back[:confirm].line).to eq("/reload spikey --to #{short(version("A"))} --yes")
      expect(reload(engine, "spikey --to #{short(version("A"))}")[:confirm].line).to eq(back[:confirm].line)
      expect(reload(engine, "spikey --list")[:output])
        .to include("#{short(version("A"))} loaded, a question is open (`/reload spikey --to #{short(version("A"))} --yes` applies it)")
      applied = reload(engine, back[:confirm].line.delete_prefix("/reload "))
      expect(applied[:output]).not_to include("earlier question")
      expect(command(engine)).to eq("spikey A")
    end

    it "applies --to HASH --yes for a version that isn't the open question's, and says so" do
      install("spikey", version("v0"))
      engine = build_engine
      renamed = version("B", tool: "spikey_pong")
      asked_b = reload(engine, "spikey --from #{folder(work, "spikey", renamed)}")
      other = version("C", tool: "spikey_other")
      reload(engine, "spikey --from #{folder(work, "spikey", other)}") # now C's question is the open one
      applied = reload(engine, asked_b[:confirm].line.delete_prefix("/reload "))
      expect(applied[:output]).to start_with("spikey@#{short(renamed)} (a trial from #{work}); was ")
      expect(applied[:output].lines.first).to include("(from an earlier question)")
      expect(command(engine)).to eq("spikey B")
    end

    it "says nothing of a question for --to HASH --yes to a version no question was about" do
      install("spikey", version("v0"))
      engine = build_engine
      reload(engine, "spikey --from #{folder(work, "spikey", version("A"))}")
      reload(engine, "spikey --from #{folder(work, "spikey", version("B"))}")
      renamed = version("C", tool: "spikey_other")
      reload(engine, "spikey --from #{folder(work, "spikey", renamed)}") # C's question is open
      applied = reload(engine, "spikey --to #{short(version("A"))} --yes")
      expect(applied[:output]).to start_with("spikey@#{short(version("A"))} again (a trial from #{work}); was ")
      expect(applied[:output]).not_to include("question")
    end

    it "keeps a trial folder's differing manifest keys when a --to apply follows an ask" do
      install("spikey", version("v0"))
      engine = build_engine
      renamed = version("A", tool: "spikey_pong")
      extra = { "settings" => { "level" => { "type" => "string" } } }
      asked = reload(engine, "spikey --from #{folder(work, "spikey", renamed, extra: extra)}")
      expect(asked[:confirm]).not_to be_nil

      applied = reload(engine, "spikey --to #{short(renamed)} --yes")
      expect(applied[:output]).to include(
        "Its folder's manifest.yml also differs in settings: not part of the trial"
      )
    end
  end
end
