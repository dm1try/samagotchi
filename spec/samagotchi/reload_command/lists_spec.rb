# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session_commands"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# The bytes bare /reload and /reload NAME --list print, pinned through
# ReloadCommand alone: the start version, the installed one (a --dev
# link), a trial with another hash on disk, a failed mark, and the two
# ways a plugin isn't loaded (it failed at the start, it was installed
# after it). Plan C0 moves where the facts come from, never these words.
RSpec.describe "ReloadCommand's lists (the bytes /reload prints)" do
  let(:tmpdir) { Dir.mktmpdir("reload-lists-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:clock) { Time.local(2026, 12, 12, 14, 2, 3) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  def version(name, word, raises: false)
    hook = raises ? "raise 'boom #{word}'" : "(event[:marks] ||= []) << '#{word}'"
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/#{name}", "#{name}") { |_args, _ctx| "#{name} #{word}" }
          chi.on(:before_turn) { |event| #{hook} }
        end
      end
    RUBY
  end

  def folder(path, name, source)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(path, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => {}, "plugin" => plugin))
    path
  end

  def install(name, source, dev: false)
    src = folder(File.join(tmpdir, "src-#{name}"), name, source)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def reload(engine, line)
    output, status, = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
    [output, status]
  end

  def short(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")[0, 8]

  # Time.now fixed while +block+ runs (KeptVersion#ran_at, --list's "ran").
  def at_clock
    allow(Time).to receive(:now).and_return(clock)
    yield
  ensure
    allow(Time).to receive(:now).and_call_original
  end

  it "prints each shape of bare /reload in the installed order, and --list's versions" do
    install("alpha", version("alpha", "v1"))
    delta = install("delta", version("delta", "v1"), dev: true)
    install("epsilon", version("epsilon", "v1"))
    File.write(File.join(Samagotchi::InstalledBundles.dir, "epsilon", "plugin", "plugin.rb"), "class Plugin\n  def register(chi\nend\n")
    beta = install("beta", version("beta", "v1"), dev: true)
    install("gamma", version("gamma", "v1"))
    engine = at_clock { Samagotchi::Engine.new(client: client) }
    install("zeta", version("zeta", "v1"))

    trial = File.join(tmpdir, "trial-beta")
    gamma_trial = File.join(tmpdir, "trial-gamma")
    at_clock do
      expect(reload(engine, "beta --from #{folder(trial, "beta", version("beta", "A"))}").last).to eq(:ok)
      folder(beta, "beta", version("beta", "v2"))
      folder(delta, "delta", version("delta", "v2"))
      expect(reload(engine, "delta").last).to eq(:ok)
      expect(reload(engine, "gamma --from #{folder(gamma_trial, "gamma", version("gamma", "B", raises: true))}").last).to eq(:ok)
    end
    engine.instance_variable_get(:@hooks).fire(:before_turn, {})

    expect(reload(engine, "")).to eq([<<~TEXT.chomp, :ok])
      the plugins in this worker (`/reload NAME --list` shows one's kept versions):
      - alpha@#{short(version("alpha", "v1"))}, the version this worker started on
      - beta@#{short(version("beta", "A"))}, a trial from #{trial}; on disk #{short(version("beta", "v2"))}
      - delta@#{short(version("delta", "v2"))}, the installed one (linked from #{delta})
      - epsilon: not loaded in this worker
      - gamma@#{short(version("gamma", "B", raises: true))}, a trial from #{gamma_trial}; on disk #{short(version("gamma", "v1"))}; marked failed (plugin.rb (bundle gamma) before_turn hook)
      - zeta: not loaded in this worker
    TEXT

    expect(reload(engine, "gamma --list")).to eq([<<~TEXT.chomp, :ok])
      gamma: 2 versions kept in this worker, the newest run first:
      - #{short(version("gamma", "B", raises: true))} running, failed (plugin.rb (bundle gamma) before_turn hook: RuntimeError: boom B), a trial from #{gamma_trial}, ran #{clock.strftime("%H:%M:%S")}
      - #{short(version("gamma", "v1"))} loaded, the version this worker started on, ran #{clock.strftime("%H:%M:%S")}
    TEXT
    expect(reload(engine, "epsilon --list")).to eq(["this worker kept no version of epsilon", :error])
  end

  it "prints a plugin that runs but was uninstalled after the start with its way out (plan J2), never a guard" do
    install("alpha", version("alpha", "v1"))
    install("omega", version("omega", "v1"))
    warden = version("warden", "v1").sub("chi.on(:before_turn)", "chi.on(:before_tool_call, on_error: :fail_closed) { |_e| }\n    chi.on(:before_turn)")
    install("warden", warden)
    engine = Samagotchi::Engine.new(client: client)
    %w[omega warden].each { |name| FileUtils.rm_rf(File.join(Samagotchi::InstalledBundles.dir, name)) }

    expect(reload(engine, "")).to eq([<<~TEXT.chomp, :ok])
      the plugins in this worker (`/reload NAME --list` shows one's kept versions):
      - alpha@#{short(version("alpha", "v1"))}, the version this worker started on
      - omega@#{short(version("omega", "v1"))}, the version this worker started on (uninstalled since; --out takes it out)
    TEXT
  end

  it "says the two empty cases in their words" do
    without = Samagotchi::Engine.new(client: client, plugins: false)
    expect(reload(without, "")).to eq(["this session loads no plugins", :ok])
    expect(reload(without, "alpha --list")).to eq(["this session loads no plugins", :error])
    expect(reload(Samagotchi::Engine.new(client: client), "")).to eq(["no installed bundle has a plugin", :ok])
  end
end
