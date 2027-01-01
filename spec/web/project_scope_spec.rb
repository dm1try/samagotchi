# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"
require "open3"
require "rack/mock"

require "samagotchi/web/app"
require "samagotchi/web/session_hub"
require "support/session_hubs"
require "samagotchi/session"
require "samagotchi/session_manager"

# ?dir= on the list and the page, dir on create, /api/info: the page's
# project scope (plans/project-scope.md §2 "Web").
RSpec.describe Samagotchi::Web::App do
  # Records spawns instead of forking workers (the list is the hub's).
  class ScopeSpawnRecorder
    attr_reader :spawn_calls

    def initialize
      @spawn_calls = []
    end

    def spawn_session(prompt:, state_dir: nil, **kw)
      @spawn_calls << kw
      Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: kw[:working_directory] || Dir.pwd)
    end
  end

  def git(*args)
    out, status = Open3.capture2e("git", "-c", "user.name=x", "-c", "user.email=x@x",
                                  "-c", "init.defaultBranch=main", *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?

    out
  end

  around do |example|
    Dir.mktmpdir("web-scope") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
      hub.stop
    end
  end

  let(:state_dir) { File.join(@tmp, "state") }
  let(:manager) { ScopeSpawnRecorder.new }
  let(:hub) { Samagotchi::Web::SessionHub.new(state_dir: state_dir) }
  let(:app) { described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub) }
  let(:repo_a) { File.join(@tmp, "alpha").tap { |dir| git("init", "-q", dir) } }
  let(:repo_b) { File.join(@tmp, "beta").tap { |dir| git("init", "-q", dir) } }
  let(:plain) { File.join(@tmp, "plain").tap { |dir| FileUtils.mkdir_p(dir) } }

  def call(path, method: "GET", body: nil)
    status, headers, chunks = app.call(Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1", method: method,
                                                                      input: body))
    [status, headers, chunks.join]
  end

  def session_in(dir)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: dir, now: next_stamp).tap do |s|
      s.save(state_dir: state_dir, now: next_stamp)
    end
  end

  def q(dir) = Rack::Utils.escape(dir)

  describe "GET /api/sessions?dir=" do
    it "lists the folder's project only, a subfolder included; X-Total-Count counts the same" do
      a1 = session_in(repo_a)
      session_in(repo_b)
      a2 = session_in(File.join(repo_a, "lib").tap { |dir| FileUtils.mkdir_p(dir) })
      session_in(plain)
      hub.scan

      _, _, body = call("/api/sessions?dir=#{q(repo_a)}")
      expect(JSON.parse(body).map { |s| s["id"] }).to eq([a2.id, a1.id])

      _, headers, body = call("/api/sessions?dir=#{q(repo_a)}&limit=1&offset=1")
      expect(JSON.parse(body).map { |s| s["id"] }).to eq([a1.id])
      expect(headers["X-Total-Count"]).to eq("2")
    end

    it "lists every session without dir or for a folder in no repo" do
      3.times { |i| session_in(i.zero? ? repo_a : plain) }
      hub.scan

      expect(JSON.parse(call("/api/sessions")[2]).size).to eq(3)
      expect(JSON.parse(call("/api/sessions?dir=#{q(plain)}")[2]).size).to eq(3)
    end

    it "answers 400 invalid_dir for a missing or relative folder" do
      [File.join(@tmp, "gone"), "relative/path"].each do |dir|
        status, _, body = call("/api/sessions?dir=#{q(dir)}")
        expect([status, JSON.parse(body)["error"]]).to eq([400, "invalid_dir"])
      end
    end
  end

  describe "GET /api/projects" do
    it "lists the live projects and marks the current scope and default project" do
      session_in(repo_a)
      session_in(repo_b)
      hub.scan

      page = described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub, start_dir: repo_b)
      dir = File.join(repo_b, "lib").tap { |path| FileUtils.mkdir_p(path) }
      status, headers, chunks = page.call(Rack::MockRequest.env_for("/api/projects?dir=#{q(dir)}", "HTTP_HOST" => "127.0.0.1"))
      body = chunks.join
      rows = JSON.parse(body)

      expect(status).to eq(200)
      expect(headers["Cache-Control"]).to eq("no-store")
      expect(rows.map { |row| [row["root"], row["default"], row["current"]] }).to eq([
        [repo_b, true, true],
        [repo_a, false, false]
      ])
      expect(rows.first).to include("dir" => repo_b, "sessions" => 1, "waiting" => 0)
    end

    it "answers 503 without a hub and 400 for an invalid dir" do
      no_hub = described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0)
      status, _, chunks = no_hub.call(Rack::MockRequest.env_for("/api/projects", "HTTP_HOST" => "127.0.0.1"))
      body = chunks.join
      expect([status, JSON.parse(body)["error"]]).to eq([503, "no_hub"])

      status, _, body = call("/api/projects?dir=#{q(File.join(@tmp, "gone"))}")
      expect([status, JSON.parse(body)["error"]]).to eq([400, "invalid_dir"])
    end
  end

  describe "POST /api/projects" do
    def create_project(dir)
      call("/api/projects", method: "POST", body: JSON.generate(dir: dir))
    end

    it "marks a new folder and returns its real root and directory" do
      target = File.join(@tmp, "notes")

      status, _, body = create_project(target)

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "created", "root" => target, "dir" => target)
      id = Samagotchi::MemoryPaths.lookup(target).id
      expect(id).to match(/\Anotes-\h{8}\z/)
      expect(File.read(File.join(target, Samagotchi::MemoryPaths::MARKER))).to eq("#{Samagotchi::ProjectInit::MARKER_TEXT}id: #{id}\n")
    end

    it "does not mark a git folder" do
      status, _, body = create_project(repo_a)

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "git", "root" => repo_a, "dir" => repo_a)
      expect(File.exist?(File.join(repo_a, Samagotchi::MemoryPaths::MARKER))).to be(false)
    end

    it "creates a missing folder inside a git repo without marking it" do
      target = File.join(repo_a, "new", "sub")

      status, _, body = create_project(target)

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "git", "root" => repo_a, "dir" => target)
      expect(File.directory?(target)).to be(true)
      expect(File.exist?(File.join(target, Samagotchi::MemoryPaths::MARKER))).to be(false)
    end

    it "reports an already-marked folder without rewriting it" do
      FileUtils.mkdir_p(File.join(plain, ".chi"))
      File.write(File.join(plain, Samagotchi::MemoryPaths::MARKER), "original")

      status, _, body = create_project(plain)

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "already_marked", "root" => plain, "dir" => plain)
      expect(File.read(File.join(plain, Samagotchi::MemoryPaths::MARKER))).to eq("original")
    end

    it "expands ~/ against the server's home" do
      allow(Dir).to receive(:home).and_return(@tmp)
      target = File.join(@tmp, "notes")

      status, _, body = create_project("~/notes")

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "created", "root" => target, "dir" => target)
    end

    it "rejects a user tilde path and a relative path" do
      ["~nosuchuser/x", "relative/path"].each do |dir|
        status, _, body = create_project(dir)
        expect([status, JSON.parse(body)["error"]]).to eq([400, "invalid_dir"])
      end
    end

    it "refuses home and reports a path blocked by a file" do
      allow(Dir).to receive(:home).and_return(@tmp)
      status, _, body = create_project(@tmp)
      expect([status, JSON.parse(body)["error"]]).to eq([422, "above_home"])
      expect(JSON.parse(body)["detail"]).to include("is $HOME")

      file = File.join(@tmp, "file")
      File.write(file, "")
      status, _, body = create_project(File.join(file, "child"))
      expect([status, JSON.parse(body)["error"]]).to eq([422, "write_failed"])
      expect(JSON.parse(body)["detail"]).to include(file)
    end

    it "strips the path and normalizes `..` before deciding, making and resolving" do
      target = File.join(@tmp, "notes")

      status, _, body = create_project("  #{File.join(@tmp, "other", "..", "notes")}\n")

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "created", "root" => target, "dir" => target)
    end

    it "makes only the normalized folder in a git repository" do
      status, _, body = create_project(File.join(repo_a, "stray", "..", "new").to_s)

      expect(status).to eq(200)
      expect(JSON.parse(body)).to eq("outcome" => "git", "root" => repo_a, "dir" => File.join(repo_a, "new"))
      expect(File.directory?(File.join(repo_a, "new"))).to be(true)
      expect(File.exist?(File.join(repo_a, "stray"))).to be(false)
    end

    it "words a git folder that can't be made like ProjectInit does" do
      file = File.join(repo_a, "afile")
      File.write(file, "")

      status, _, body = create_project(File.join(file, "child"))

      expect([status, JSON.parse(body)["error"]]).to eq([422, "write_failed"])
      expect(JSON.parse(body)["detail"]).to start_with("couldn't create #{File.join(file, "child")}: ")
    end

    it "answers invalid_json for a bad body" do
      status, _, body = call("/api/projects", method: "POST", body: "{")

      expect([status, JSON.parse(body)["error"]]).to eq([400, "invalid_json"])
    end
  end

  describe "POST /api/sessions with dir" do
    it "starts the chat in that folder, and in the server's cwd without one" do
      call("/api/sessions", method: "POST", body: JSON.generate(prompt: "hi", dir: repo_a))
      call("/api/sessions", method: "POST", body: JSON.generate(prompt: "hi"))

      expect(manager.spawn_calls).to eq([{ client_id: Samagotchi::ClientId::WEB_CREATE, working_directory: repo_a },
                                         { client_id: Samagotchi::ClientId::WEB_CREATE, working_directory: Dir.pwd }])
    end

    it "starts a chat without one in chi web's start folder, not its cwd" do
      app = described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub, start_dir: repo_b)
      app.call(Rack::MockRequest.env_for("/api/sessions", "HTTP_HOST" => "127.0.0.1", method: "POST",
                                                          input: JSON.generate(prompt: "hi")))

      expect(manager.spawn_calls).to eq([{ client_id: Samagotchi::ClientId::WEB_CREATE, working_directory: repo_b }])
    end

    it "refuses a folder that doesn't exist" do
      status, _, body = call("/api/sessions", method: "POST", body: JSON.generate(prompt: "hi", dir: "/nope/gone"))

      expect([status, JSON.parse(body)["error"]]).to eq([400, "invalid_dir"])
      expect(manager.spawn_calls).to be_empty
    end
  end

  describe "GET /api/info" do
    it "says it is chi web, with the dir, newest_workers, session_commands, remote_attach, bound_grants, chain_delete, stop_tasks, delete_plan_all, on_demand_bundles, ask, ask_last, ask_create, ask_follow, ask_last_answers, mcp, agent_sender, reply_for and peer_mail features and the newest installed chi" do
      hub.scan
      status, _, body = call("/api/info")

      expect(status).to eq(200)
      expect(JSON.parse(body)).to include("app" => "chi-web", "version" => Samagotchi::VERSION, "pid" => Process.pid,
                                          "cwd" => Dir.pwd, "start_dir" => Dir.pwd, "features" => %w[dir newest_workers session_commands remote_attach bound_grants chain_delete stop_tasks delete_plan_all on_demand_bundles ask ask_last ask_create ask_follow ask_last_answers mcp agent_sender reply_for peer_mail],
                                          "installed" => Samagotchi::VERSION, "available" => nil, "update_blocked" => nil, "auto" => "off", "proxy" => nil)
    end
  end

  describe "the page" do
    it "carries the project's name and root for a dir in a repo, and where an all-view chat starts" do
      _, _, body = call("/?dir=#{q(File.join(repo_a))}")

      expect(body).to include(%(data-project-name="alpha"))
      expect(body).to include(%(data-project-dir="#{repo_a.sub(Dir.home, "~")}"))
      expect(body).to include(%(data-server-dir="#{Dir.pwd.sub(Dir.home, "~")}"))
      # The owner's home, for a claim link's quote (claim_link.js).
      expect(body).to include(%(data-home="#{Dir.home}"))
    end

    it "names the project an all view came from (?from=), to link back to its view" do
      _, _, body = call("/?scope=all&from=#{q(repo_a)}")

      expect(body).to include(%(data-back-name="alpha"), %(data-back-dir="#{repo_a}"))
      expect(body).not_to include("data-project-name")
    end

    it "offers the start folder's project as the way back when the all view names none" do
      Dir.chdir(repo_b) { expect(call("/?scope=all")[2]).to include(%(data-back-name="beta"), %(data-back-dir="#{repo_b}")) }
      Dir.chdir(plain) { expect(call("/")[2]).not_to include("data-back-name") }
      Dir.chdir(plain) { expect(call("/?from=#{q(plain)}")[2]).not_to include("data-back-name") }
      Dir.chdir(plain) { expect(call("/?from=%2Fnope")[2]).not_to include("data-back-name") }
      body = scoped_call(repo_a, "/?scope=all")
      expect(body).to include(%(data-back-name="alpha"), %(data-back-dir="#{repo_a}"), %(data-server-dir="#{repo_a.sub(Dir.home, "~")}"))
    end

    it "has no way back in a project view" do
      expect(call("/?dir=#{q(repo_a)}")[2]).not_to include("data-back-name")
    end

    it "has no project for a folder in no repo or a bad dir, nor for no dir with ?scope=all" do
      ["/?scope=all", "/?dir=#{q(plain)}", "/?dir=%2Fnope", "/?dir=%2Fnope&scope=all"].each do |path|
        expect(scoped_call(repo_a, path)).not_to include("data-project-name", "data-scope-dir")
      end
    end

    # A bare page: the start folder's project (data-scope-dir: the page
    # scopes its list, its stream and new chats to it), or every session.
    def scoped_call(start_dir, path)
      app = described_class.new(manager: manager, state_dir: state_dir, bridge_wait_timeout: 0, hub: hub, start_dir: start_dir)
      app.call(Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1"))[2].join
    end

    it "is the start folder's project view without ?dir, a subfolder's too" do
      body = scoped_call(repo_a, "/")
      expect(body).to include(%(data-project-name="alpha"), %(data-scope-dir="#{repo_a}"))
      expect(body).not_to include("data-back-name")

      lib = File.join(repo_a, "lib").tap { |dir| FileUtils.mkdir_p(dir) }
      expect(scoped_call(lib, "/")).to include(%(data-project-name="alpha"), %(data-scope-dir="#{lib}"))
    end

    it "is every session without ?dir when the start folder is in no repo or gone" do
      [plain, File.join(@tmp, "gone")].each do |start|
        body = scoped_call(start, "/")
        expect(body).not_to include("data-project-name", "data-scope-dir")
      end
    end

    it "lets ?dir= pick the project over the start folder's, and over ?scope=all" do
      body = scoped_call(repo_a, "/?dir=#{q(repo_b)}&scope=all")
      expect(body).to include(%(data-project-name="beta"))
      expect(body).not_to include("data-scope-dir")
    end
  end
end
