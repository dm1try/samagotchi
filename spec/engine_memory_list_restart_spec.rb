# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "yaml"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/turn_flow"
require_relative "support/cache_log"
require_relative "support/fake_provider_server"

# A session's worker starts again after a memory changed: with nothing else
# changed the prompt keeps the memory lists it had, and one context note says
# what changed (Engine::MemoryListPart). Real Engines on a real HTTP server,
# the session through its file.
RSpec.describe Samagotchi::Engine, "the memory lists after a worker's restart" do
  include CacheLog

  let(:tmp) { File.realpath(Dir.mktmpdir("memory-list-restart")) }
  let(:project) { File.join(tmp, "project") }
  let(:state_dir) { File.join(tmp, "state", "samagotchi", "sessions") }
  let(:server) { FakeProviderServer.start }
  let(:model) { "oai:chat-a" }
  let(:header) { "# Memory index\n\n" }
  let(:one) { "- **one** · project · 2026-12-01 · 10 — first" }
  let(:two) { "- **two** · project · 2026-12-02 · 20 — second" }
  let(:three) { "- **three** · project · 2026-12-03 · 30 — third" }

  around do |example|
    FakeProviderServer.without_webmock do
      FileUtils.mkdir_p(project)
      with_config_home(File.join(tmp, "config")) do
        with_env("XDG_STATE_HOME" => File.join(tmp, "state")) { Dir.chdir(project) { example.run } }
      end
    end
  ensure
    server.stop
    FileUtils.rm_rf(tmp)
  end

  before do
    configure
    server.default("/v1/models", json: { data: [{ id: "chat-a" }] })
    log_to(File.join(tmp, "chi.log"))
    write_index(one)
  end

  def configure(**more)
    host = { "host" => "127.0.0.1", "port" => server.port, "api" => "openai" }
    config = {
      "default" => { "model" => model }, "hosts" => { "oai" => host, "alt" => host.dup },
      "toolkit" => { "suggest" => { "mode" => "off" } }, "context" => { "candidates" => { "mode" => "off" } },
      "recap" => { "enabled" => false }, "cache" => { "warmup" => "off" }, "retry" => { "max" => 0 }, **more
    }
    File.write(File.join(tmp, "config", "samagotchi", "config.yml"), YAML.dump(config))
  end

  def write_index(*lines, head: header, scope: "project")
    dir = Samagotchi::MemoryPaths.scope_dir(scope)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "index.md"), "#{head}#{lines.join("\n")}\n")
  end

  def reply(text = "ok")
    chunk = ->(delta, finish) { "data: #{JSON.generate(id: "c", choices: [{ index: 0, delta: delta, finish_reason: finish }])}\n\n" }
    server.enqueue("/v1/chat/completions", sse: [chunk.call({ content: text }, nil), chunk.call({}, "stop"), "data: [DONE]\n\n"])
  end

  # A new worker on the session's file (nil: a new session): [engine, session].
  def worker(session = nil)
    session&.save(state_dir: state_dir)
    engine = described_class.new(host_registry: Samagotchi::HostRegistry.new, model_name: model)
    engine.interface = :worker
    engine.session_state_dir = state_dir
    loaded = session ? Samagotchi::Session.load(session.id, state_dir: state_dir) : new_session
    engine.session = loaded
    [engine, loaded]
  end

  def new_session = Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: project)

  def turn(engine, session, prompt = "go")
    reply
    engine.run_turn(session, prompt)
  end

  # A session after one turn of its first worker.
  def ran_once
    worker.then do |engine, session|
      turn(engine, session)
      session
    end
  end

  # The session's next worker, after one turn.
  def next_worker(session, prompt = "again")
    worker(session).tap { |engine, loaded| turn(engine, loaded, prompt) }
  end

  def notes(session) = session.messages.select { |message| message[:source] == "memory list" }

  def restart_records
    log_records.select { |record| record.event == "index_restart" }.map { |record| record.fields.map { |key, value| "#{key}=#{value}" }.join(" ") }
  end

  def requests = server.requests.select { |request| request.path == "/v1/chat/completions" }.map { |request| request.json["messages"] }

  it "keeps the prompt byte for byte and says what changed in one note before the turn's prompt" do
    session = ran_once
    head = session.messages.first[:content]
    edited = one.sub("first", "other")
    write_index(edited, two)
    _, loaded = next_worker(session)

    expect(loaded.messages.first[:content]).to eq(head)
    expect(loaded.messages.map { |message| message[:kind] || message[:role] }).to eq(%w[system user model note user model])
    first, second = requests
    expect(second.first(first.size)).to eq(first)
    note = notes(loaded).first
    expect(note).to include(note_id: match(/\Amemory-list-1-\h{12}\z/), source: "memory list")
    expect(note[:content]).to match(/\A\[CONTEXT NOTE from memory list, \d\d:\d\d\]\nThe memory list in your system prompt is from/)
    expect(Samagotchi::ContextNote.text_of(note)).to end_with("Project memories:\nNew:\n#{two}\nEdited (the line now):\n#{edited}")
    expect(restart_records).to eq(["kept=yes why=only_list new=1 edited=1 removed=0"])
    expect(cache_lines).to eq([])
  end

  it "sends the lists as they are, without a note, when anything else changed too" do
    session = ran_once
    write_index(two)
    File.write(File.join(project, "AGENTS.md"), "New rules\n")
    _, loaded = next_worker(session)
    expect(loaded.messages.first[:content]).to include(two, "New rules")
    expect(notes(loaded)).to eq([])
    expect(restart_records).to eq(["kept=no why=other_change new=1 edited=0 removed=1"])
  end

  it "sends the lists as they are with memory.index_on_restart: fresh, and says keep would have helped" do
    session = ran_once
    write_index(two)
    configure("memory" => { "index_on_restart" => "fresh" })
    _, loaded = next_worker(session)
    expect(loaded.messages.first[:content]).to include(two)
    expect(loaded.messages.first[:content]).not_to include(one)
    expect(notes(loaded)).to eq([])
    expect(restart_records).to eq(["kept=no why=setting new=1 edited=0 removed=1"])
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=new_worker"])
  end

  it "keeps the lists over 20 changed memories, not over 21" do
    many = (1..21).map { |n| "- **m#{n}** · project · 2026-12-02 · 1" }
    { 20 => "kept=yes why=only_list new=20 edited=0 removed=0", 21 => "kept=no why=cap new=21 edited=0 removed=0" }.each do |count, line|
      write_index(one)
      session = ran_once
      write_index(one, *many.first(count))
      _, loaded = next_worker(session)
      expect(restart_records.last).to eq(line)
      expect(notes(loaded).size).to eq(count == 20 ? 1 : 0)
    end
  end

  it "sends the lists as they are when a line that names no memory changed, or a scope got its first" do
    session = ran_once
    write_index(one, head: "# My own header\n\n")
    session = next_worker(session).last
    write_index("- **tool** · system · 2026-12-02 · 1", scope: "system", head: "# Other\n\n")
    next_worker(session)
    expect(restart_records).to match([eq("kept=no why=lines new=0 edited=0 removed=0"), start_with("kept=no why=lines new=1 ")])
  end

  it "sends the lists as they are when the saved prompt is not the one the saved parts are of" do
    session = ran_once
    session.messages[0] = { role: "system", content: "#{session.messages[0][:content]} " }
    write_index(two)
    _, loaded = next_worker(session)
    expect(loaded.messages.first[:content]).to include(two)
    expect(notes(loaded)).to eq([])
    expect(restart_records).to eq(["kept=no why=no_head"])
  end

  it "sends the lists as they are when the prompt with the old ones is not the sent prompt" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    builder = engine.instance_variable_get(:@prompt_builder)
    allow(builder).to(receive(:keep_index).and_wrap_original { |original, lists, changes| original.call(lists.transform_values { |text| "#{text}x" }, changes) })
    turn(engine, loaded)
    expect(loaded.messages.first[:content]).to include(two)
    expect(notes(loaded)).to eq([])
    expect(restart_records).to eq(["kept=no why=digest new=1 edited=0 removed=1"])
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=new_worker"])
  end

  it "still runs the turn, with the lists as they are, when they can't be compared" do
    session = ran_once
    write_index(two)
    allow(Samagotchi::MemoryIndex::Changes).to receive(:between).and_raise("no")
    _, loaded = next_worker(session)
    expect(loaded.messages.first[:content]).to include(two)
    expect(notes(loaded)).to eq([])
  end

  it "compares nothing for a new session, an unchanged list and parts an older chi saved" do
    session = next_worker(ran_once).last
    session.prompt_parts = session.prompt_parts.map { |part| part.with(head: nil) }
    write_index(two)
    _, loaded = next_worker(session)
    expect(loaded.messages.first[:content]).to include(two)
    expect(restart_records).to eq([])
  end

  it "keeps the lists over many restarts, with a note only when more changed" do
    session = ran_once
    head = session.messages.first[:content]
    write_index(one, two)
    session = next_worker(session).last
    session = next_worker(session).last
    expect(notes(session).size).to eq(1)

    write_index(two, three)
    session = next_worker(session).last
    expect(session.messages.first[:content]).to eq(head)
    expect(notes(session).map { |note| note[:note_id] }).to match([start_with("memory-list-1-"), start_with("memory-list-2-")])
    expect(Samagotchi::ContextNote.text_of(notes(session).last)).to end_with("New:\n#{two}\n#{three}\nRemoved: one")
    expect(restart_records.map { |line| line[/kept=\w+/] }).to eq(["kept=yes"] * 3)
  end

  it "still compares after a /model (or a served model's first listing) emptied the session's parts" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    engine.switch_model!(model)
    expect(loaded.prompt_parts).to eq([])
    turn(engine, loaded)
    expect(loaded.messages.first[:content]).to include(one)
    expect(restart_records).to eq(["kept=yes why=only_list new=1 edited=0 removed=1"])
  end

  it "tells the model once when the current lists are in the prompt again" do
    session = ran_once
    write_index(two)
    engine, loaded = next_worker(session)
    engine.switch_model!("alt:chat-a")
    2.times { turn(engine, loaded) }
    expect(loaded.messages.first[:content]).to include(two)
    expect(notes(loaded).size).to eq(2)
    expect(Samagotchi::ContextNote.text_of(notes(loaded).last)).to start_with("The memory list in your system prompt is current again.")
    expect(notes(loaded).last[:note_id]).to eq("memory-list-2-#{Samagotchi::PromptPart.digest_of("")}")
  end

  it "takes the note from the prompt that was sent, though a reset lands right after its build" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    builder = engine.instance_variable_get(:@prompt_builder)
    allow(engine).to(receive(:record_prompt_parts).and_wrap_original { |original, *args| original.call(*args).tap { builder.reset! } })
    turn(engine, loaded)
    expect(loaded.messages.first[:content]).to include(one)
    expect(notes(loaded).size).to eq(1)
  end

  # A wake turn (a finished task, a peer's mail): a continue turn whose
  # opening is in the conversation already, with the notes that came with it.
  it "puts the note before the opening of a turn chi starts itself" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    before = loaded.messages.dup
    engine.add_context_note(loaded, { note_id: "wake", source: "task x", text: "done", turn_start: true, turn_id: "T-wake" })
    engine.add_context_note(loaded, { note_id: "beside", source: "task y", text: "done too" })
    reply
    engine.run_turn(loaded, nil, continue: true, id: "T-wake")

    expect(loaded.messages.first(before.size)).to eq(before)
    expect(loaded.messages.drop(before.size).map { |message| message[:source] || message[:role] })
      .to eq(["memory list", "task x", "task y", "model"])
    first, second = requests
    expect(second.first(first.size)).to eq(first)
    expect(second.last["content"]).to include("done too")
  end

  it "keeps the note last when a continue goes on from an earlier turn: what was sent stays in place" do
    session = ran_once
    engine, loaded = worker(session)
    engine.add_context_note(loaded, { note_id: "wake", source: "task x", text: "done", turn_start: true, turn_id: "T-old" })
    reply
    engine.run_turn(loaded, nil, continue: true, id: "T-old")
    sent = loaded.messages.dup
    write_index(two)
    engine, loaded = worker(loaded)
    reply
    engine.run_turn(loaded, nil, continue: true)

    expect(loaded.messages.first(sent.size)).to eq(sent)
    expect(loaded.messages.drop(sent.size).map { |message| message[:source] || message[:role] }).to eq(["memory list", "model"])
  end

  it "adds a note again that was removed, under a new number" do
    session = ran_once
    write_index(two)
    session = next_worker(session).last
    write_index(two, three)
    session = next_worker(session).last
    session.messages = session.messages.reject { |message| message[:note_id].to_s.start_with?("memory-list-1-") }
    write_index(two)
    session = next_worker(session).last
    expect(notes(session).map { |note| note[:note_id][/\Amemory-list-\d+/] }).to eq(%w[memory-list-2 memory-list-3])
  end

  it "keeps the note, once, when the turn it came with fails or is rolled back" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    flow = Samagotchi::TurnFlow.new(engine: engine)
    flow.before_prompt_turn
    server.enqueue("/v1/chat/completions", status: 400, json: { error: { message: "no" } })
    error = begin
      engine.run_turn(loaded, "fails")
    rescue Samagotchi::LLM::ProviderError => e
      e
    end
    expect(flow.prompt_turn_failed(error: error)).to eq(:restored)
    expect(notes(loaded).size).to eq(1)
    turn(engine, loaded)
    expect(notes(loaded).size).to eq(1)
    expect(requests.last.count { |message| message["content"].to_s.include?("from memory list") }).to eq(1)
  end

  it "announces the note once the turn started" do
    session = ran_once
    write_index(two)
    engine, loaded = worker(session)
    events = []
    engine.subscribe(observer: ->(event) { events << event })
    turn(engine, loaded)
    types = events.map { |event| event[:type] }
    expect(types.index(:context_added)).to be > types.index(:turn_started)
    expect(events.find { |event| event[:type] == :context_added }).to include(source: "memory list", label: "memory list",
                                                                              note_id: start_with("memory-list-1-"))
  end
end
