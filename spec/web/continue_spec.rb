# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/web/session_hub"
require "samagotchi/session"
require "samagotchi/session_manager"

# POST /api/sessions with continues: the next link of a session chain
# (SessionContinue.run; spec/session_continue_spec.rb has its rules).
RSpec.describe Samagotchi::Web::App, "POST /api/sessions continues" do
  around do |example|
    Dir.mktmpdir("web-continue") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    end
  end

  let(:state_dir) { File.join(@tmp, "state") }
  let(:folder) { File.join(@tmp, "proj").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:app) { described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0) }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  def create(body)
    status, _headers, chunks = (@app || app).call(Rack::MockRequest.env_for("/api/sessions", "HTTP_HOST" => "127.0.0.1",
                                                                                   method: "POST", input: JSON.generate(body)))
    [status, JSON.parse(chunks.join)]
  end

  def previous_link
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:gemma-small", working_directory: folder).tap do |s|
      s.first_preview = "you are coordinator again"
      s.messages = [{ role: "user", content: "you are coordinator again" }, { role: "assistant", content: "ok" }]
      s.save(state_dir: state_dir)
    end
  end

  def archived?(id) = Samagotchi::ArchiveStore.archived?(Samagotchi::Session.session_dir(id, state_dir: state_dir))

  it "starts an idle next link in the previous one's folder and model, with its preview, and archives the previous one" do
    previous = previous_link

    status, body = create(continues: previous.id[0, 8], idle: true)

    expect(status).to eq(201), body.inspect
    expect(body).to include("continues" => previous.id, "working_directory" => folder, "model_name" => "main:gemma-small",
                            "status" => "idle", "first_preview" => "you are coordinator again")
    expect(archived?(previous.id)).to be(true)
    expect(archived?(body["id"])).to be(false)
    expect(body).to include("model_warning" => nil, "notice_lines" => [])
  end

  it "starts the next link on a model given beside continues (model or model_name)" do
    previous = previous_link

    status, body = create(continues: previous.id, idle: true, model: "main:other-model")

    expect(status).to eq(201), body.inspect
    expect(body).to include("continues" => previous.id, "model_name" => "main:other-model", "model_warning" => nil)

    status, body = create(continues: body["id"], idle: true, model_name: "main:third-model")
    expect(status).to eq(201), body.inspect
    expect(body["model_name"]).to eq("main:third-model")
  end

  context "with config.yml's hosts" do
    before do
      stub_hosts_config("main" => { "host" => "localhost", "port" => 8080 })
    end

    it "answers 400 invalid_model for a given model whose host config.yml doesn't have, archiving nothing" do
      previous = previous_link

      status, body = create(continues: previous.id, idle: true, model: "gone:org/model")

      expect(status).to eq(400)
      expect(body).to include("error" => "invalid_model")
      expect(body["detail"]).to include("unknown host 'gone'")
      expect(archived?(previous.id)).to be(false)
      expect(Process).not_to have_received(:spawn)
    end

    it "falls back to the default model when the previous link's host is gone, with a saved notice line saying so" do
      previous = previous_link
      previous.model_name = "gone:org/model"
      previous.save(state_dir: state_dir)

      status, body = create(continues: previous.id, idle: true)

      expect(status).to eq(201), body.inspect
      expect(body["model_name"]).to eq(Samagotchi::HostConfig.model_ref("spec-model").ref)
      expect(body).to include("model_warning" => nil,
                              "notice_lines" => [match(%r{\Agone:org/model can't run \(unknown host 'gone'.*\); started on spec-model\z})])
      expect(archived?(previous.id)).to be(true)
    end
  end

  it "answers a continued link with 409 continued and the link that continues it, so the page opens that one" do
    previous = previous_link
    _, first = create(continues: previous.id, idle: true)

    status, body = create(continues: previous.id, idle: true)

    expect(status).to eq(409)
    expect(body).to include("error" => "continued", "next_id" => first["id"])
    expect(body["detail"]).to include("was continued as #{first["id"]}")
  end

  it "refuses dir, llm_context or thinking beside continues, a continues that is no id, and an unknown session" do
    previous = previous_link

    expect(create(continues: previous.id, idle: true, model: "x", dir: folder, llm_context: {}))
      .to eq([400, { "error" => "invalid_continues",
                     "detail" => "continues takes the previous session's folder, llm_context, thinking, toolkit, " \
                                 "bundles, settings and parent_answers; leave out dir, llm_context" }])
    expect(create(continues: previous.id, idle: true, thinking: "low").last["detail"]).to end_with("leave out thinking")
    expect(create(continues: 7, idle: true).first).to eq(400)
    expect(create(continues: "feedbeef", idle: true)).to eq([404, { "error" => "not_found", "detail" => "no session feedbeef" }])
    expect(archived?(previous.id)).to be(false)
    expect(Process).not_to have_received(:spawn)
  end

  it "answers 400 ambiguous_id for a prefix of several sessions" do
    %w[aaaa1111-0000-4000-8000-000000000001 aaaa2222-0000-4000-8000-000000000002].each do |id|
      previous_link.tap { |s| FileUtils.mv(Samagotchi::Session.session_file(s.id, state_dir: state_dir), Samagotchi::Session.session_file(id, state_dir: state_dir)) }
      data = JSON.parse(File.read(Samagotchi::Session.session_file(id, state_dir: state_dir)))
      File.write(Samagotchi::Session.session_file(id, state_dir: state_dir), JSON.generate(data.merge("id" => id)))
    end

    status, body = create(continues: "aaaa", idle: true)
    expect(status).to eq(400)
    expect(body).to include("error" => "ambiguous_id")
    expect(body["detail"]).to include("session id aaaa matches 2 sessions")
  end

  it "doesn't answer 404 for an error after the new link started (it did start)" do
    previous = previous_link
    hub = double("hub")
    allow(hub).to receive(:touch).and_raise(ArgumentError, "hub hiccup")
    app = described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub)

    status = begin
      app.call(Rack::MockRequest.env_for("/api/sessions", "HTTP_HOST" => "127.0.0.1", method: "POST",
                                                          input: JSON.generate(continues: previous.id, idle: true))).first
    rescue ArgumentError
      :raised
    end
    expect(status).not_to eq(404)
    expect(Samagotchi::Session.list(state_dir: state_dir).map(&:continues)).to include(previous.id)
  end

  it "moves an open delegate to the new link and names it in moved" do
    previous = previous_link
    child = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: folder,
                                            parent_id: previous.id, delegate: true)
    child.save(state_dir: state_dir)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: state_dir), "done")
    hub = instance_double(Samagotchi::Web::SessionHub, touch: nil, installed: nil)
    @app = described_class.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub)

    status, body = create(continues: previous.id, idle: true)

    expect(status).to eq(201), body.inspect
    expect(body["moved"]).to eq([child.id])
    expect(Samagotchi::Session.load(child.id, state_dir: state_dir).parent_id).to eq(body["id"])
    expect([archived?(previous.id), archived?(child.id)]).to eq([true, false])
    [previous.id, body["id"], child.id].each { |sid| expect(hub).to have_received(:touch).with(sid) }
  end

  it "answers the opener the page prefills: the previous link's first typed message when it continues one, else null" do
    first = previous_link
    status, body = create(continues: first.id, idle: true)
    expect([status, body["opener"]]).to eq([201, nil])
    second = Samagotchi::Session.load(body["id"], state_dir: state_dir)
    second.messages += [{ role: "user", content: "check the queue", turn_id: "t1" }]
    second.save(state_dir: state_dir)

    status, body = create(continues: second.id, idle: true)

    expect([status, body["opener"]]).to eq([201, "check the queue"])
  end

  it "answers moved: [] when nothing moved" do
    status, body = create(continues: previous_link.id, idle: true)
    expect([status, body["moved"]]).to eq([201, []])
    expect(body["moved_context"]).to eq("moved" => [], "stayed" => [])
  end

  it "answers the attached context that moved and stayed (moved_context)" do
    previous = previous_link
    own = Samagotchi::ContextSources.session_location(previous.id, state_dir: state_dir)
    own.add(Samagotchi::ContextSources::Source.new(name: "ci", cmd: "x", every_seconds: nil, why: nil, hint: nil,
                                                   scope: nil, added_by: "cli", created_at: nil))
    own.add(Samagotchi::ContextSources::Source.new(name: "notes", cmd: nil, every_seconds: nil, why: nil, hint: nil,
                                                   scope: nil, added_by: "cli", created_at: nil))

    status, body = create(continues: previous.id, idle: true)

    expect(status).to eq(201), body.inspect
    expect(body["moved_context"]).to eq("moved" => ["ci"], "stayed" => [{ "name" => "notes", "why" => "pushed" }])
  end

  it "answers 409 transition_busy, archiving nothing, while another holds the previous link's transition lock" do
    stub_const("Samagotchi::SessionContinue::LOCK_WAIT", 0.02)
    previous = previous_link
    dir = Samagotchi::Session.session_dir(previous.id, state_dir: state_dir)
    FileUtils.mkdir_p(dir)
    held = File.open(File.join(dir, Samagotchi::SessionTransition::LOCK), File::RDWR | File::CREAT, 0o600) # rubocop:disable Style/FileOpen -- held open on purpose, closed in the ensure
    held.flock(File::LOCK_EX)

    status, body = create(continues: previous.id, idle: true)

    expect(status).to eq(409)
    expect(body).to include("error" => "transition_busy", "reason" => "transition_busy", "session_id" => previous.id)
    expect(archived?(previous.id)).to be(false)
  ensure
    held&.close
  end

  it "answers 409 open_children naming a delegate still open that can't move (a one-turn chi run holds it)" do
    previous = previous_link
    child = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: folder,
                                            parent_id: previous.id, delegate: true)
    child.save(state_dir: state_dir)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: state_dir), "done")
    lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(child.id, state_dir: state_dir), kind: "tui")

    status, body = create(continues: previous.id, idle: true)

    expect(status).to eq(409)
    expect(body).to include("error" => "open_children", "ids" => [child.id])
    expect(archived?(previous.id)).to be(false)
  ensure
    lock&.release
  end
end
