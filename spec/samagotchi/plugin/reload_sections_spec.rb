# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plan K1: /reload NAME for a plugin with prompt sections, in a real
# Engine. A changed text asks the cache question (as a changed tool) and
# rebuilds the prompt once; equal texts ask nothing and rebuild nothing; a
# section that does not read refuses the version.
RSpec.describe "Plugin reload with prompt sections" do
  let(:tmpdir) { Dir.mktmpdir("plugin-reload-sections-") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }
  let(:session) { Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
    allow_any_instance_of(Samagotchi::Engine).to receive_messages(history?: true, cache_restart_tokens: 41_000, cache_restart_cached: nil, cache_restart_price: nil)
  end

  after { FileUtils.rm_rf(tmpdir) }

  around do |example|
    FileUtils.rm_rf(Samagotchi::Paths.plugin_data_dir("probe"))
    example.run
  ensure
    FileUtils.rm_rf(Samagotchi::Paths.plugin_data_dir("probe"))
  end

  # A plugin whose section teach gives +text+ (Ruby: +block+ instead), a
  # comment +note+ (a code-only edit), and a tool when +tool+.
  def version(text, block: nil, tool: nil, note: "", section: "teach", command: nil)
    body = block || text.inspect
    <<~RUBY
      # #{note}
      class Plugin
        def register(chi)
          #{"chi.prompt_section(#{section.inspect}) { |_ctx| #{body} }" if section}
          #{"chi.tool(#{tool.inspect}, 'ping', params: { text: { type: 'string' } }) { |_args, _ctx| 'pong' }" if tool}
          #{"chi.command(#{command.inspect}, 'cmd') { |_args, _ctx| 'cmd' }" if command}
        end
      end
    RUBY
  end

  def folder(path, name, source, required: false, memories: {})
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    memories.each { |key, text| File.write(File.join(path, key), text) }
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    plugin["required"] = true if required
    files = memories.transform_values { |text| "sha256:#{Digest::SHA256.hexdigest(text)}" }
    File.write(File.join(path, "manifest.yml"), YAML.dump("name" => name, "version" => "1.0.0", "files" => files, "plugin" => plugin))
    path
  end

  def install(name, source, required: false, dev: true, memories: {})
    src = folder(File.join(tmpdir, "src-#{name}"), name, source, required: required, memories: memories)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true, dev: dev).run
    src
  end

  def edit(src, source) = File.write(File.join(src, "plugin.rb"), source)

  def build_engine = Samagotchi::Engine.new(client: client).tap { |engine| engine.session = session }

  def reload(engine, line)
    output, status, changed, ask = Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true)
    { output: output, status: status, changed: changed, confirm: ask }
  end

  def short(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")[0, 8]

  def sections(engine) = engine.instance_variable_get(:@prompt_sections)

  def last_good(engine) = sections(engine).instance_variable_get(:@last_good)

  def work = File.join(tmpdir, "work", "probe")

  describe "an installed plugin with only a section" do
    it "reloads a code-only edit with no question and no rebuild: the prompt's bytes stay the same" do
      src = install("probe", version("Call probe when asked."))
      engine = build_engine
      before = engine.system_prompt
      allow(engine).to receive(:prompt_changed!).and_call_original

      edit(src, version("Call probe when asked.", note: "code only"))
      answer = reload(engine, "probe")

      expect(answer[:output]).to eq("probe reloaded: #{short(version("Call probe when asked."))} → " \
                                    "#{short(version("Call probe when asked.", note: "code only"))}, 1 prompt section. " \
                                    "From the next turn on.")
      expect(engine).not_to have_received(:prompt_changed!)
      expect(engine.system_prompt).to eq(before)
    end

    it "asks first for a changed text, changing nothing; the apply line loads it and the next prompt has it" do
      src = install("probe", version("OLD TEXT"))
      engine = build_engine
      expect(engine.system_prompt).to include("From probe (teach):\nOLD TEXT")
      good = last_good(engine).dup
      new_source = version("NEW TEXT, longer")
      edit(src, new_source)

      asked = reload(engine, "probe")
      expect(asked[:output]).to start_with("probe's version on disk (#{short(new_source)}) changes its prompt section teach " \
                                           "(8 → 16 characters).\nThe next turn starts without a prompt cache")
      expect(asked[:confirm].line).to eq("/reload probe --to #{short(new_source)} --yes")
      expect(asked[:confirm].title).to eq("Reload probe?")
      expect(last_good(engine)).to eq(good)
      expect(engine.system_prompt).to include("OLD TEXT")
      expect(engine.plugin_runtime.record("probe").code_hash[0, 8]).to eq(short(version("OLD TEXT")))

      allow(engine).to receive(:prompt_changed!).and_call_original
      applied = reload(engine, "probe --to #{short(new_source)} --yes")
      expect(applied[:output].lines.map(&:chomp)).to eq([
        "probe@#{short(new_source)} (the installed one (linked from #{src})); was #{short(version("OLD TEXT"))}, " \
        "the version this worker started on, 1 prompt section. From the next turn on.",
        "Its prompt text changed (teach: 16 characters): the next turn's prompt is rebuilt; the prompt cache restarts once."
      ])
      expect(engine).to have_received(:prompt_changed!).once
      prompt = engine.system_prompt
      expect(prompt).to include("From probe (teach):\nNEW TEXT, longer")
      expect(prompt).not_to include("OLD TEXT")
    end

    it "keeps the text the reload read when the new block fails at a later build, never the old version's" do
      $k1_section_raises = false
      src = install("probe", version("OLD TEXT"))
      engine = build_engine
      expect(engine.system_prompt).to include("OLD TEXT")
      later = version(nil, block: "$k1_section_raises ? raise('later') : 'NEW TEXT'")
      edit(src, later)
      expect(reload(engine, "probe")[:confirm]).not_to be_nil
      expect(reload(engine, "probe --to #{short(later)} --yes")[:status]).to eq(:ok) # no build since: no last good text
      $k1_section_raises = true
      allow(Samagotchi::Log).to receive(:warn)
      engine.prompt_changed!

      prompt = engine.system_prompt
      expect(prompt).to include("From probe (teach):\nNEW TEXT")
      expect(prompt).not_to include("OLD TEXT")
    ensure
      $k1_section_raises = nil
    end

    it "says an installed bundle of two sections can reload" do
      install("teacher", <<~RUBY, dev: false)
        class Plugin
          def register(chi)
            chi.prompt_section("picks") { |ctx| "Draw picks." unless ctx.delegate? }
            chi.prompt_section("walk") { |ctx| "Draw a walk." unless ctx.delegate? }
          end
        end
      RUBY
      engine = build_engine
      row = engine.plugin_runtime.state.find { |state_row| state_row.bundle == "teacher" }
      expect(row.to_h).to include(state: "running", registered: { prompt_sections: 2 }, reload: { can: true })
    end

    it "asks and rebuilds for a version that drops a section whose block gives nothing now but the prompt still holds" do
      flag = File.join(tmpdir, "flag")
      File.write(flag, "FILE TEXT")
      src = install("probe", version(nil, block: "File.exist?(#{flag.inspect}) ? File.read(#{flag.inspect}) : nil"))
      engine = build_engine
      expect(engine.system_prompt).to include("FILE TEXT")
      File.delete(flag)
      dropped = version(nil, section: nil, command: "/probe")
      edit(src, dropped)

      asked = reload(engine, "probe")
      expect(asked[:output]).to start_with("probe's version on disk (#{short(dropped)}) drops its prompt section teach.")
      reload(engine, "probe --to #{short(dropped)} --yes")
      expect(engine.system_prompt).not_to include("FILE TEXT")
    end

    it "stays equal when the running block gives nothing now and the new one gives the built text again" do
      flag = File.join(tmpdir, "flag")
      File.write(flag, "FILE TEXT")
      src = install("probe", version(nil, block: "File.exist?(#{flag.inspect}) ? File.read(#{flag.inspect}) : nil"))
      engine = build_engine
      before = engine.system_prompt
      File.delete(flag)
      allow(engine).to receive(:prompt_changed!).and_call_original

      edit(src, version("FILE TEXT"))
      answer = reload(engine, "probe")
      expect(answer[:confirm]).to be_nil
      expect(answer[:output]).not_to include("prompt text changed")
      expect(engine).not_to have_received(:prompt_changed!)
      expect(engine.system_prompt).to eq(before)
    end

    it "still rebuilds the prompt for a changed text when a step after the swap raises" do
      src = install("probe", version("OLD TEXT"))
      engine = build_engine
      expect(engine.system_prompt).to include("OLD TEXT")
      new_source = version("NEW TEXT")
      edit(src, new_source)
      reload(engine, "probe")
      allow(engine.plugin_registries).to receive(:loaded).and_return(->(*) { raise "record broke" })

      expect { reload(engine, "probe --to #{short(new_source)} --yes") }.to raise_error(RuntimeError, "record broke")
      prompt = engine.system_prompt
      expect(prompt).to include("From probe (teach):\nNEW TEXT")
      expect(prompt).not_to include("OLD TEXT")
    end

    it "words a 4-digit size with a comma" do
      src = install("probe", version("a" * 1870))
      engine = build_engine
      edit(src, version("b" * 1902))
      expect(reload(engine, "probe")[:output]).to include("changes its prompt section teach (1,870 → 1,902 characters).")
    end

    {
      "a block that raises" => ["raise 'boom'", "RuntimeError: boom"],
      "a ScriptError" => ["raise NotImplementedError, 'not yet'", "NotImplementedError: not yet"],
      "a non-String" => ["42", "returned Integer, not a String or nil"],
      "an over-long text" => ["'x' * 2001", "is over 2000 characters"]
    }.each do |what, (block, why)|
      it "refuses #{what}: the version that ran keeps running with its text, and the version is marked refused" do
        src = install("probe", version("GOOD"))
        engine = build_engine
        engine.system_prompt
        bad = version(nil, block: block)
        edit(src, bad)

        answer = reload(engine, "probe")
        expect(answer).to include(status: :error,
                                  output: "probe not reloaded: prompt section teach: #{why}; still running #{short(version("GOOD"))}")
        expect(engine.plugin_runtime.record("probe").code_hash[0, 8]).to eq(short(version("GOOD")))
        expect(engine.plugin_runtime.versions.matching("probe", short(bad)).first.refused).to include("prompt section teach")
        engine.prompt_changed!
        expect(engine.system_prompt).to include("From probe (teach):\nGOOD")
      end
    end

    it "words a version that drops its section and one that adds its first" do
      src = install("probe", version("TEXT", command: "/probe"))
      engine = build_engine
      dropped = version(nil, section: nil, command: "/probe")
      edit(src, dropped)
      expect(reload(engine, "probe")[:output]).to start_with("probe's version on disk (#{short(dropped)}) drops its prompt section teach.")
      reload(engine, "probe --to #{short(dropped)} --yes")
      expect(engine.system_prompt).not_to include("From probe")

      added = version("BACK", section: "again", command: "/probe")
      edit(src, added)
      expect(reload(engine, "probe")[:output]).to start_with("probe's version on disk (#{short(added)}) adds prompt section again " \
                                                             "(4 characters).")
    end

    it "asks one question when a tool and a section change at once" do
      src = install("probe", version("ONE", tool: "probe_a"))
      engine = build_engine
      both = version("TWO!", tool: "probe_b")
      edit(src, both)

      asked = reload(engine, "probe")
      expect(asked[:output].lines.first.chomp).to eq("probe's version on disk (#{short(both)}) declares probe_b; drops probe_a; " \
                                                     "changes its prompt section teach (3 → 4 characters).")
      applied = reload(engine, "probe --to #{short(both)} --yes")
      expect(applied[:output].lines.drop(1).map(&:chomp)).to eq([
        "Its tools changed: the next turn declares them.",
        "Its prompt text changed (teach: 4 characters): the next turn's prompt is rebuilt; the prompt cache restarts once."
      ])
    end

    it "keeps a guard with a section a guard" do
      install("probe", version("GUARD"), required: true)
      engine = build_engine
      expect(reload(engine, "probe")[:output]).to start_with("probe is a guard")
    end

    it "says the plugin can reload in the state" do
      install("probe", version("TEXT"))
      engine = build_engine
      row = engine.plugin_runtime.state.find { |state_row| state_row.bundle == "probe" }
      expect(row.to_h).to include(reload: { can: true })
    end
  end

  describe "a test bundle with a tool and a section" do
    it "asks once to come in, once for an edit of both, and goes out asking once, its text gone from the next prompt" do
      engine = build_engine
      first = version("TEST TEXT", tool: "probe_search")
      folder(work, "probe", first)

      asked = reload(engine, "probe --from #{work}")
      expect(asked[:output].lines.first.chomp).to eq("probe's version in #{work} (#{short(first)}) declares probe_search; " \
                                                     "adds prompt section teach (9 characters).")
      came = reload(engine, "probe --to #{short(first)} --yes")
      expect(came[:output].lines.first.chomp).to eq("probe@#{short(first)} is in, a test bundle from #{work}: 1 tool, " \
                                                    "1 prompt section. /reload probe --out takes it out")
      expect(engine.system_prompt).to include("From probe (teach):\nTEST TEXT")

      second = version("TEST TEXT 2", tool: "probe_search")
      folder(work, "probe", second)
      expect(reload(engine, "probe --from #{work}")[:output])
        .to start_with("probe's version in #{work} (#{short(second)}) changes its prompt section teach (9 → 11 characters).")

      out = reload(engine, "probe --out")
      expect(out[:output]).to start_with("Taking probe out (#{short(first)}) drops probe_search and its prompt section teach.")
      gone = reload(engine, "probe --out --yes")
      expect(gone[:output].lines.map(&:chomp)).to eq([
        "probe is out (was #{short(first)}): its 1 tool, 1 prompt section are gone. /reload probe --back loads it again",
        "Its tools are no longer declared from the next turn on.",
        "Its prompt text is gone: the next turn's prompt is rebuilt; the prompt cache restarts once."
      ])
      expect(engine.system_prompt).not_to include("From probe")
    end

    it "asks to take out a section whose block gives nothing now but the prompt still holds, and removes it" do
      flag = File.join(tmpdir, "flag")
      File.write(flag, "TEXT FROM FILE")
      engine = build_engine
      from_file = version(nil, block: "File.exist?(#{flag.inspect}) ? File.read(#{flag.inspect}) : nil")
      folder(work, "probe", from_file)
      reload(engine, "probe --to #{short(from_file)} --yes") if reload(engine, "probe --from #{work}")[:confirm]
      expect(engine.system_prompt).to include("TEXT FROM FILE")
      File.delete(flag)

      out = reload(engine, "probe --out")
      expect(out[:output]).to start_with("Taking probe out (#{short(from_file)}) drops its prompt section teach.")
      reload(engine, "probe --out --yes")
      expect(engine.system_prompt).not_to include("TEXT FROM FILE")
    end

    it "goes back to the version before with --back, asking first when its text differs" do
      engine = build_engine
      first = version("FIRST")
      folder(work, "probe", first)
      reload(engine, "probe --to #{short(first)} --yes") if reload(engine, "probe --from #{work}")[:confirm]
      second = version("SECOND")
      folder(work, "probe", second)
      reload(engine, "probe --to #{short(second)} --yes") if reload(engine, "probe --from #{work}")[:confirm]
      expect(engine.system_prompt).to include("From probe (teach):\nSECOND")

      back = reload(engine, "probe --back")
      expect(back[:output]).to start_with("probe's kept version (#{short(first)}) changes its prompt section teach (6 → 5 characters).")
      reload(engine, back[:confirm].line.delete_prefix("/reload "))
      expect(engine.system_prompt).to include("From probe (teach):\nFIRST")
      reload(engine, "probe --out --yes")
      expect(engine.system_prompt).not_to include("From probe")
    end

    it "loads a section-only test bundle that adds its first section, and says its one section is gone at the out" do
      engine = build_engine
      only = version("ONLY")
      folder(work, "probe", only)
      asked = reload(engine, "probe --from #{work}")
      expect(asked[:output]).to start_with("probe's version in #{work} (#{short(only)}) adds prompt section teach (4 characters).")
      reload(engine, "probe --to #{short(only)} --yes")
      expect(reload(engine, "probe --out --yes")[:output]).to start_with("probe is out (was #{short(only)}): its 1 prompt section is gone.")
    end
  end

  describe "installed after the start" do
    it "loads with /reload NAME and says nothing of memories waiting: its prompt text rebuilt the prompt" do
      engine = build_engine
      install("probe", version("LATE"), dev: false, memories: { "probe_notes.md" => "notes\n" })
      asked = reload(engine, "probe")
      applied = reload(engine, asked[:confirm].line.delete_prefix("/reload "))
      expect(applied[:output]).not_to include("memories")
      expect(applied[:output]).to include("Its prompt text changed (teach: 4 characters): the next turn's prompt is rebuilt")
      expect(engine.system_prompt).to include("From probe (teach):\nLATE")
    end
  end
end
