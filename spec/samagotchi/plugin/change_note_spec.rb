# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_inbox"
require "samagotchi/reload_command"
require "samagotchi/memory_bundle/installer"

# Plan C2 in a real Engine: the model is told when the user switches a
# plugin, and when a version this worker switched to fails a hook for the
# first time: one context note from plugins, through the road `chi note`
# takes (SessionInbox.write_note, absorbed by Engine#add_context_note).
RSpec.describe "Plugin change notes (Engine#plugin_note)" do
  let(:tmpdir) { Dir.mktmpdir("plugin-change-note-") }
  let(:state) { File.join(tmpdir, "state") }
  let(:client) { instance_double(Samagotchi::Client, complete: nil) }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around { |example| with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it") { example.run } }

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  # A plugin of version +word+: a command and a before_turn hook (+raises+:
  # one that raises). No tool, so a switch changes no declared tool.
  def version(word, raises: false)
    hook = raises ? "raise 'boom #{word}'" : "(event[:marks] ||= []) << '#{word}'"
    <<~RUBY
      class Plugin
        def register(chi)
          chi.command("/spikey", "spikey") { |_args, _ctx| "spikey #{word}" }
          chi.on(:before_turn) { |event| #{hook} }
        end
      end
    RUBY
  end

  def folder(path, source)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, "plugin.rb"), source)
    plugin = { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }
    File.write(File.join(path, "manifest.yml"),
               YAML.dump({ "name" => "spikey", "version" => "1.0.0", "files" => {}, "plugin" => plugin }))
    path
  end

  def install(source)
    src = folder(File.join(tmpdir, "src-spikey"), source)
    Samagotchi::MemoryBundle::Installer.new(source: src, name: "spikey", scope: "system", strict: true).run
  end

  def short(source) = Digest::SHA256.hexdigest("plugin.rb #{Digest::SHA256.hexdigest(source)}\n")[0, 8]

  def trial(word, raises: false) = folder(File.join(tmpdir, "trial-#{word}"), version(word, raises: raises))

  # A worker's Engine on a saved session; +replied+: it has a model reply.
  def worker_engine(replied: true, interface: :worker, session: nil)
    engine = Samagotchi::Engine.new(client: client)
    unless session
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
      session.messages = [{ role: "user", content: "hi" }, *([{ role: "model", content: "hello" }] if replied)]
      session.save(state_dir: state)
    end
    engine.instance_variable_set(:@session, session)
    engine.session_state_dir = state
    engine.interface = interface
    engine
  end

  def reload(engine, line)
    Samagotchi::ReloadCommand.new(engine: engine).run(line, confirm: true, user_ui: true).first
  end

  def fire(engine) = engine.instance_variable_get(:@hooks).fire(:before_turn, {})

  def notes(engine)
    dir = Samagotchi::Session.session_dir(engine.session.id, state_dir: state)
    Samagotchi::SessionInbox.find_new_note_files(dir).map { |file| Samagotchi::SessionInbox.read_note(file) }
  end

  describe "a switch" do
    it "puts the user's answer and the line on chi self plugins into the session, as a note from plugins" do
      install(version("v0"))
      engine = worker_engine
      answer = reload(engine, "spikey --from #{trial("A")}")
      expect(answer).to start_with("spikey@#{short(version("A"))}, a trial from #{tmpdir}/trial-A; was #{short(version("v0"))}")

      expect(notes(engine).map { |note| note.slice(:source, :text) })
        .to eq([{ source: "plugins", text: "#{answer}\nThe user reloaded it. `chi self plugins` says what runs now. " \
                                            "#{Samagotchi::Plugin::ReloadWords::AGENT_ROAD}" }])
      # The agent's road is the note's only: the person's answer (the row) never holds it.
      expect(answer).not_to include("plugin_reload")
      expect(Samagotchi::Plugin::ReloadWords.switch_note_bundle(notes(engine).first[:text])).to eq("spikey")
    end

    it "writes no note for a reload that changed nothing, a refusal or a question's form" do
      install(version("v0"))
      engine = worker_engine
      expect(reload(engine, "spikey")).to start_with("spikey: already running what is on disk")
      expect(reload(engine, "spikey --back")).to start_with("this worker has no earlier good version")
      expect(reload(engine, "nope")).to eq("no bundle named nope is installed")
      expect(reload(engine, "spikey --list")).to include("spikey")
      expect(notes(engine)).to be_empty
    end

    it "writes none before the session's first model reply, outside a worker, or with no session" do
      install(version("v0"))
      empty = worker_engine(replied: false)
      reload(empty, "spikey --from #{trial("A")}")
      expect(notes(empty)).to be_empty

      one_turn = worker_engine(interface: :non_interactive)
      reload(one_turn, "spikey --from #{trial("B")}")
      expect(notes(one_turn)).to be_empty

      bare = Samagotchi::Engine.new(client: client)
      bare.interface = :worker
      expect(Samagotchi::SessionInbox).not_to receive(:write_note)
      expect(reload(bare, "spikey --from #{trial("C")}")).to start_with("spikey@")
    end

    it "keeps the switch and its answer when the note can't be written, with a log record" do
      install(version("v0"))
      engine = worker_engine
      allow(Samagotchi::Log).to receive(:warn).and_call_original
      [Samagotchi::Session::NotFound.new("x"), Samagotchi::SessionInbox::NoteRejected.new("too big"), IOError.new("disk")]
        .each_with_index do |error, index|
          allow(Samagotchi::SessionInbox).to receive(:write_note).and_raise(error)
          expect(reload(engine, "spikey --from #{trial("E#{index}")}")).to start_with("spikey@#{short(version("E#{index}"))}")
          expect(engine.plugin_runtime.record("spikey").code_hash).to start_with(short(version("E#{index}")))
          expect(Samagotchi::Log).to have_received(:warn)
            .with(:plugins, "plugin_note_failed", hash_including(error: error.class.name))
        end
    end
  end

  describe "a hook failure" do
    it "adds the first failure of a version switched to: the line the UIs get, its ways back, and who reloads" do
      install(version("v0"))
      engine = worker_engine
      reload(engine, "spikey --from #{trial("A", raises: true)}")
      2.times { fire(engine) }

      failure = notes(engine).drop(1)
      expect(failure.size).to eq(1)
      expect(failure.first[:source]).to eq("plugins")
      expect(failure.first[:text]).to match(
        %r{\Aplugin\.rb \(bundle spikey\) before_turn hook failed \(RuntimeError: boom A\): .*\. spikey@#{short(version("A", raises: true))} is marked failed: `/reload spikey --back` loads #{short(version("v0"))}; `/reload spikey` loads the installed one\. The user types /reload; the agent asks with plugin_reload\.\z}
      )
    end

    it "tells a new version's marking failure in the switch's window, where its label still holds the old line" do
      install(version("v0"))
      engine = worker_engine
      routes = engine.instance_variable_get(:@hook_routes)
      reload(engine, "spikey --from #{trial("B", raises: true)}")
      fire(engine) # B's line holds the label now
      allow(routes).to receive(:guardrail_notify).and_call_original
      # The new hooks are live from the swap on; the old lines are forgotten
      # only after the record: fire in between.
      allow(Samagotchi::Plugin::Swap).to receive(:call).and_wrap_original do |original, *args, **kwargs|
        original.call(*args, **kwargs).tap { fire(engine) }
      end

      reload(engine, "spikey --from #{trial("C", raises: true)}")

      expect(routes).to have_received(:guardrail_notify).with(/boom C/, label: "plugins")
      window = notes(engine).map { |note| note[:text] }.grep(/\Aplugin\.rb .*boom C/)
      expect(window.size).to eq(1)
      # The version that failed and its real way back, not the one running
      # until the record (B, failed too: --back skips it).
      expect(window.first).to include("spikey@#{short(version("C", raises: true))} is marked failed: " \
                                      "`/reload spikey --back` loads #{short(version("v0"))}; " \
                                      "`/reload spikey` loads the installed one.")
    end

    it "adds nothing for a hook that raises in a session that never reloaded" do
      install(version("v0", raises: true))
      engine = worker_engine
      fire(engine)
      expect(engine.instance_variable_get(:@hook_routes).hook_failures_message).to include("boom v0")
      expect(notes(engine)).to be_empty
    end

    it "breaks neither the hook nor its line when the note can't be written" do
      install(version("v0"))
      engine = worker_engine
      reload(engine, "spikey --from #{trial("A", raises: true)}")
      allow(Samagotchi::SessionInbox).to receive(:write_note).and_raise(Samagotchi::Session::NotFound.new("gone"))
      allow(Samagotchi::Log).to receive(:warn).and_call_original

      expect { fire(engine) }.not_to raise_error
      expect(engine.instance_variable_get(:@hook_routes).hook_failures_message).to include("boom A")
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:plugins, "plugin_note_failed", hash_including(error: "Samagotchi::Session::NotFound"))
    end
  end

  describe "a worker's start" do
    it "tells the model the start line: the bundle ran another version until its worker left" do
      install(version("v0"))
      first = worker_engine
      reload(first, "spikey --from #{trial("A")}")
      dir = Samagotchi::Session.session_dir(first.session.id, state_dir: state)
      Samagotchi::SessionInbox.find_new_note_files(dir).each { |file| File.delete(file) }

      later = worker_engine(session: first.session)
      later.announce_load_events!

      expect(notes(later).map { |note| note.slice(:source, :text) }).to eq(
        [{ source: "plugins", text: "spikey ran another version (#{short(version("A"))}) until its worker left; " \
                                    "this worker runs the installed one (#{short(version("v0"))})" }]
      )
    end

    it "writes no start note before the session's first model reply" do
      install(version("v0"))
      first = worker_engine(replied: false)
      reload(first, "spikey --from #{trial("A")}")

      later = worker_engine(session: first.session)
      later.announce_load_events!
      expect(notes(later)).to be_empty
    end
  end

  describe "the prompt cache" do
    it "leaves the system prompt as it was: the note is the conversation's last message" do
      install(version("v0"))
      engine = worker_engine
      session = engine.session
      prompt = engine.system_prompt(record: false)
      reload(engine, "spikey --from #{trial("A")}")
      notes(engine).each { |note| engine.add_context_note(session, note) }

      expect(engine.system_prompt(record: false)).to eq(prompt)
      expect(session.messages.first(2).map { |m| m[:role] }).to eq(%w[user model])
      expect(session.messages.last).to include(role: "system", kind: "note", source: "plugins")
      expect(session.messages.last[:content]).to start_with("[CONTEXT NOTE from plugins, ")
    end
  end
end
