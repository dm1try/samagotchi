# frozen_string_literal: true

require "json"
require "stringio"
require "tmpdir"
require "spec_helper"
require "support/participants_bundle"
require "samagotchi/send_command"
require "samagotchi/sessions_command"
require "samagotchi/owner_lock"
require_relative "support/remote_backend"
require "samagotchi/participants"

# SessionAccess::Remote's own side, against chi web's Rack app in this
# process: the server check, the errors it raises, the wait it repeats, and
# what chi send --new sends (the same session as on this machine). The
# commands' behaviour on both backends is in their own specs
# (RemoteBackend.both).
RSpec.describe Samagotchi::SessionAccess::Remote do
  let(:tmpdir) { Dir.mktmpdir("remote-access") }
  let(:locks) { [] }
  let(:app) { RemoteBackend.app(state_dir: tmpdir) }
  let(:transport) { RemoteBackend::RackTransport.new(app) }
  let(:remote) { described_class.new(RemoteBackend.entry, transport: transport, sleeper: ->(_s) {}) }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  before { allow(Process).to receive(:spawn).and_return(12_345) }

  after do
    locks.each(&:release)
    FileUtils.rm_rf(tmpdir)
  end

  def make(owner: nil, status: "idle", id: nil, scratch: false)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir, scratch: scratch).tap do |s|
      s.id = id if id
      s.status = status
      s.last_prompt = "hi"
      s.save(state_dir: tmpdir)
      locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(s.id, state_dir: tmpdir), kind: owner) if owner
    end
  end

  # A transport that answers +replies+ in turn (the last one repeats) after
  # a chi web's GET /api/info.
  def scripted(*replies, info: { app: "chi-web", version: "9.9.9", features: ["session_commands"] }, clock: nil, on_call: nil)
    calls = []
    fake = lambda do |method, path, **opts|
      calls << [method, path, opts]
      on_call&.call(path)
      next Samagotchi::SessionAccess::HTTPTransport::Reply.of(200, JSON.generate(info)) if path == "/api/info"

      status, body = replies.size > 1 ? replies.shift : replies.first
      Samagotchi::SessionAccess::HTTPTransport::Reply.of(status, JSON.generate(body))
    end
    clock = clock ? { clock: clock } : {}
    [described_class.new(RemoteBackend.entry, transport: fake, sleeper: ->(_s) {}, **clock), calls]
  end

  describe "#deliver_turn without a clear answer" do
    def deliver(remote) = remote.deliver_turn("s-1", prompt: "x", client_id: "cli:send", images: [])

    it "says it isn't known whether the message arrived: chi web's own words, a lost reply, a proxy's error" do
      words = Samagotchi::SessionManager::Arrival.unknown_words
      told, = scripted([504, { error: "worker_timeout", detail: words, arrival: "unknown" }])
      lost, = scripted([200, {}], on_call: ->(path) { raise Samagotchi::SessionAccess::RemoteUnanswered, "gone" if path.end_with?("/turn") })
      proxies = [502, 504].map { |status| scripted([status, {}]).first }

      expect(deliver(told)).to have_attributes(status: :timeout, arrival_unknown?: true, detail: words)
      expect(deliver(lost)).to have_attributes(status: :timeout, arrival_unknown?: true,
                                               detail: end_with("check the session before you send it again (gone)"))
      expect(proxies.map { |remote| deliver(remote) }).to all(have_attributes(status: :timeout, arrival_unknown?: true))
    end

    it "keeps chi web's words for one that surely was not sent" do
      told, = scripted([504, { error: "worker_timeout", detail: "not sent" }])
      failed, = scripted([500, { error: "enqueue_failed", detail: "could not write turn input" }])

      expect(deliver(told)).to have_attributes(status: :timeout, arrival_unknown?: false, detail: "not sent")
      expect(deliver(failed)).to have_attributes(status: :failed, detail: "could not write turn input")
    end
  end

  # chi sessions stop's read before the stop (GET …/holds' schedules): a
  # chi web from before the key, or a GET that fails, is no schedules and
  # never fails the stop.
  describe "#waiting_schedules" do
    it "reads the schedules beside the holds" do
      remote, calls = scripted([200, { session_id: "s-1", holds: [],
                                       schedules: [{ id: "ab12cd34ef567890", title: "reflect" }, { id: "cd34", title: nil }] }])

      expect(remote.waiting_schedules("s-1")).to eq([{ id: "ab12cd34ef567890", title: "reflect" }, { id: "cd34", title: nil }])
      expect(calls.last[0..1]).to eq([:get, "/api/sessions/s-1/holds"])
    end

    it "is empty for a chi web whose answer lacks the key, or an odd one" do
      remote, = scripted([200, { session_id: "s-1", holds: [] }])
      expect(remote.waiting_schedules("s-1")).to eq([])

      odd, = scripted([200, { session_id: "s-1", holds: [], schedules: ["x", { title: "no id" }, 3] }])
      expect(odd.waiting_schedules("s-1")).to eq([])
    end

    it "is empty when the GET fails: a 404 from an older chi web, a 403, a dead server" do
      [[404, { error: "not_found" }], [403, { error: "forbidden" }], [500, {}]].each do |reply|
        remote, = scripted(reply)
        expect(remote.waiting_schedules("s-1")).to eq([]), reply.inspect
      end

      dead = described_class.new(RemoteBackend.entry, transport: ->(*, **) { raise Errno::ECONNREFUSED }, sleeper: ->(_s) {})
      expect(dead.waiting_schedules("s-1")).to eq([])
    end
  end

  describe "an answer chi web relays" do
    it "reads chi web's 502 bridge_secret as the worker's 403 refusal for want of its secret" do
      remote, = scripted([502, { error: "bridge_secret", detail: Samagotchi::BridgeSecret.refused("s-1") }])
      reply = remote.answer("s-1", question_id: "q1", selected: ["Allow once"], freeform: nil, client_id: nil)

      expect([reply.status, reply.secret_refused?]).to eq([403, true])
    end
  end

  describe "the server" do
    it "is asked once, before the first request, whether it has the session commands' routes" do
      session = make
      remote.show(session.id)
      remote.show(session.id)

      expect(transport.requests.map(&:last).count("/api/info")).to eq(1)
      expect(transport.requests.first).to eq([:get, "/api/info"])
    end

    it "names its chi and says to update it when it lacks them, or answers 404 for a route" do
      old, = scripted([200, {}], info: { app: "chi-web", version: "0.102.0", features: %w[dir] })
      expect { old.resolve_id("ab12") }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, "remote studio runs chi 0.102.0, too old for this command through --remote: update chi there (chi update)")

      missing, = scripted([404, { error: "not_found", detail: "not found: /api/sessions/resolve" }])
      expect { missing.resolve_id("ab12") }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 9.9.9/)
    end

    # Codes beside words: a newer chi web's static 404 says no_route, so
    # reworded words still read as a missing route; an older one's words do.
    it "reads a missing route by its reason first, by its words for a chi web that sends none" do
      reworded, = scripted([404, { error: "not_found", detail: "no such page", reason: "no_route" }])
      expect { reworded.resolve_id("ab12") }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 9.9.9/)

      other, = scripted([404, { error: "not_found", detail: "not found: /api/sessions/resolve", reason: "something_else" }])
      expect { other.resolve_id("ab12") }.not_to raise_error
    end

    it "says the token was refused, and that a hostname isn't answered, naming the remote" do
      refused = described_class.new(RemoteBackend.entry(token: "wrong"),
                                    transport: RemoteBackend::RackTransport.new(app, token: "wrong"))
      expect { refused.resolve_id("ab12") }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, %r{\Aremote studio \(http://192.0.2.10:4567\): the token was refused})

      forbidden, = scripted([403, { error: "forbidden", detail: "only the host names 127.0.0.1, [::1], localhost and 192.0.2.10 are answered" }])
      expect { forbidden.resolve_id("ab12") }.to raise_error(Samagotchi::SessionAccess::RemoteFailed, /use the LAN IP 192.0.2.10, not a hostname/)
    end

    it "has the feature chi web names (Web::SessionAccessRoutes::FEATURE)" do
      expect(described_class::FEATURE).to eq(Samagotchi::Web::SessionAccessRoutes::FEATURE)
    end
  end

  describe "malformed remote answers and polling" do
    it "refuses a successful note response with no status through Remote's error mapper" do
      access, = scripted([200, {}])

      expect { access.note("s-1", text: "note", source: "cli") }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, %r{\Aremote studio \(http://192\.0\.2\.10:4567\) answered 200\z})
    end

    it "uses its injected sleeper while waiting for the worker" do
      now = 0.0
      sleeps = []
      access = described_class.new(RemoteBackend.entry, transport: transport,
                                   sleeper: ->(seconds) { sleeps << seconds; now += seconds },
                                   clock: -> { now })
      allow(access).to receive(:owner).and_return(nil)

      expect(access.await_worker("s-1", timeout: 0.25)).to be(false)
      expect(sleeps).to eq([0.1, 0.1, 0.1])
    end
  end

  describe "missing remote context" do
    let(:target) { Struct.new(:session_id).new("s-1") }

    it "matches the context_missing code" do
      body = { error: "context_missing", detail: "no source nope" }
      access, = scripted([404, body])
      expect(access.context_entry(target, "nope")).to be_nil

      access, = scripted([404, body])
      expect(access.context_remove(target, "nope")).to eq(:missing)
    end

    it "sends movable, and says it was dropped when an older chi web's 201 doesn't echo it" do
      source = Samagotchi::ContextSources::Source.new(name: "ci", cmd: "x", every_seconds: nil, why: nil, hint: nil,
                                                      scope: nil, added_by: "cli", created_at: nil, movable: false)
      access, calls = scripted([201, { status: "attached", name: "ci" }])
      expect(access.context_add(target, source)).to eq(Samagotchi::SessionAccess::ContextAdded.new(name: "ci", movable_dropped: true))
      expect(calls.last.last[:body]).to include(movable: false)

      access, = scripted([201, { status: "attached", name: "ci", movable: false }])
      expect(access.context_add(target, source).movable_dropped).to be(false)

      access, = scripted([201, { status: "attached", name: "ci" }])
      expect(access.context_add(target, source.with(movable: nil)).movable_dropped).to be(false)

      access, = scripted([201, { status: "attached", name: "pr-1" }])
      expect(access.context_add_url(target, "https://x/1", why: nil, hint: nil, added_by: "cli", movable: true))
        .to eq(Samagotchi::SessionAccess::ContextAdded.new(name: "pr-1", movable_dropped: true))
    end

    it "sends a push's text, summary, wake and hint; an older chi web's 200 is a push" do
      fetched = Samagotchi::ContextSources::Fetched.new(text: "x", summary: "s", wake: true, hint: nil)
      access, calls = scripted([200, { status: "pushed", name: "claude-outbox", before: nil, revision: "r" }])
      expect(access.context_push(target, "claude-outbox", fetched))
        .to eq(Samagotchi::SessionAccess::ContextPush.new(status: :pushed, before: nil, revision: "r", wake: nil))
      expect(calls.last.last[:body]).to eq(text: "x", summary: "s", wake: true, hint: nil)
    end

    it "maps a push's 410 context_continued to :continued with the next id; another 410 is a refusal" do
      fetched = Samagotchi::ContextSources::Fetched.new(text: "x", summary: nil, wake: false, hint: nil)
      access, = scripted([410, { error: "context_continued", next_id: "n-1", detail: "…" }])
      expect(access.context_push(target, "notes", fetched))
        .to eq(Samagotchi::SessionAccess::ContextPush.new(status: :continued, next_id: "n-1"))

      access, = scripted([410, { error: "gone", detail: "other" }])
      expect { access.context_push(target, "notes", fetched) }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, /answered 410 gone: other/)
    end

    it "maps a push's in-flight 410 and a 423 context_busy (another 423 is a refusal)" do
      fetched = Samagotchi::ContextSources::Fetched.new(text: "x", summary: nil, wake: false, hint: nil)
      access, = scripted([410, { error: "context_continued", next_id: "n-1", in_flight: true, detail: "…" }])
      expect(access.context_push(target, "notes", fetched))
        .to eq(Samagotchi::SessionAccess::ContextPush.new(status: :continued, next_id: "n-1", in_flight: true))

      access, = scripted([423, { error: "context_busy", detail: "session s-1 is busy" }])
      expect(access.context_push(target, "notes", fetched)).to eq(Samagotchi::SessionAccess::ContextPush.new(status: :busy))

      access, = scripted([423, { error: "locked", detail: "other" }])
      expect { access.context_push(target, "notes", fetched) }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, /answered 423 locked: other/)
    end

    it "maps an add's and a remove's 423 context_busy to ContextSources::Held with the words" do
      source = Samagotchi::ContextSources::Source.new(name: "ci", cmd: "x", every_seconds: nil, why: nil, hint: nil,
                                                      scope: nil, added_by: "cli", created_at: nil)
      access, = scripted([423, { error: "context_busy", detail: "session s-1 is busy" }])
      expect { access.context_add(target, source) }.to raise_error(Samagotchi::ContextSources::Held, "session s-1 is busy")

      access, = scripted([423, { error: "context_busy", detail: "session s-1 is busy" }])
      expect { access.context_remove(target, "ci") }.to raise_error(Samagotchi::ContextSources::Held, "session s-1 is busy")
    end

    it "matches no_provider by code" do
      url = "https://nope.example/1"
      expected = "no installed bundle on studio resolves #{url} (chi bundle install github-pr there for GitHub PRs)"
      access, = scripted([422, { error: "no_provider", detail: "no installed bundle resolves #{url}" }])
      expect { access.context_add_url(target, url, why: nil, hint: nil, added_by: "web") }
        .to raise_error(Samagotchi::ContextProviders::Invalid, expected)
    end
  end

  # chi web answers a turn to a session being deleted with 409
  # DeliverResult::DELETING: chi --remote send prints it as refused, in its
  # one wording (an older chi reads it as a generic failure with that detail).
  it "passes a session_deleting refusal through as refused, in its one wording" do
    deleting = Samagotchi::SessionManager::DeliverResult::DELETING
    access, = scripted([409, deleting])

    result = access.deliver_turn("s", prompt: "hi", client_id: "cli:send", images: [])

    expect(result).to have_attributes(status: :refused, code: 409, ack: deleting)
    expect(result.refusal_text).to eq("refused: #{deleting["detail"]}")
  end

  # A turn's anchors (TurnAnchors) run on this machine only: a non-empty
  # carrier is refused before any request; nil or empty sends as before.
  describe "a turn's anchors" do
    let(:anchors) { Samagotchi::TurnAnchors.new(revises: { turn_id: "123e4567-e89b-12d3-a456-426614174000" }) }

    it "refuses a non-empty one as local-only (BadRequest: exit 2), nothing sent" do
      access, calls = scripted([202, { status: "accepted", enqueued_id: "e1" }])
      expect { access.deliver_turn("s-1", prompt: "hi", client_id: "cli:send", images: [], anchors: anchors) }
        .to raise_error(Samagotchi::SessionAccess::BadRequest, /anchors run on this machine only: run it on /)
      expect(calls).to be_empty
    end

    it "sends nil or empty anchors as a turn without them" do
      [nil, Samagotchi::TurnAnchors.new].each do |none|
        access, calls = scripted([202, { status: "accepted", enqueued_id: "e1" }])
        result = access.deliver_turn("s-1", prompt: "hi", client_id: "cli:send", images: [], anchors: none)
        expect(result.status).to eq(:accepted)
        expect(calls.find { |_m, path, _o| path.end_with?("/turn") }.last[:body].keys)
          .to contain_exactly(:prompt, :client_id, :history)
      end
    end
  end

  describe "a chain delete (chi --remote sessions delete --chain)" do
    it "names the feature chi web lists (Web::App::CHAIN_DELETE_FEATURE), and that chi web lists it" do
      expect(described_class::CHAIN_DELETE_FEATURE).to eq(Samagotchi::Web::App::CHAIN_DELETE_FEATURE)
      expect(Samagotchi::Web::App::INFO_FEATURES).to include(described_class::CHAIN_DELETE_FEATURE)
    end

    it "is never sent to an older chi web, which would answer not found: update it, nothing deleted" do
      old, calls = scripted([200, {}], info: { app: "chi-web", version: "0.173.0", features: %w[session_commands] })
      expect { old.delete_chain("s", force: true) }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 0\.173\.0, too old/)
      expect(calls.map(&:first)).to eq([:get])
    end

    it "reads a delete's 409 transition_held as DeleteRefused in chi web's words, not a continue's refusal" do
      access, = scripted([409, { error: "transition_held", reason: "transition_held", session_id: "s",
                                 message: "session s is being deleted; try again in a moment" }])
      expect { access.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect([e.reason, e.message]).to eq([:transition_held, "session s is being deleted; try again in a moment"])
      }
    end

    it "reads an archive's 409 busy transition_held as ArchiveRefused in chi web's words, not a running turn's" do
      access, = scripted([409, { error: "busy", reason: "transition_held", session_id: "s", busy_id: "s",
                                 message: "session s is being continued; try again in a moment" }])
      expect { access.archive("s") }.to raise_error(Samagotchi::SessionManager::ArchiveRefused) { |e|
        expect([e.reason, e.message]).to eq([:transition_held, "session s is being continued; try again in a moment"])
      }
    end

    it "gives each new refusal its own reason and message, not a worker running" do
      access, = scripted([409, { error: "continuing", reason: "continuing", session_id: "s",
                                 message: "a continue of s is under way; try again in a moment" }],
                         [409, { error: "delegate_unmovable", reason: "delegate_unmovable", session_id: "s", ids: [],
                                 message: "moved delegates can't go back" }])
      expect { access.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect([e.reason, e.message]).to eq([:continuing, "a continue of s is under way; try again in a moment"])
      }
      expect { access.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect(e.reason).to eq(:delegate_unmovable)
      }
    end

    it "raises a 409 protection_unreadable as DeleteRefused with chi web's words" do
      words = "schedules.json is unreadable (unexpected token): fix or remove it before deleting sessions"
      access, = scripted([409, { error: "protection_unreadable", reason: "protection_unreadable", session_id: "s",
                                 message: words }])

      expect { access.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect([e.session_id, e.reason, e.message]).to eq(["s", :protection_unreadable, words])
      }
    end
  end

  describe "an agent's message" do
    def body_of(calls, path_end)
      calls.find { |_m, path, _o| path.end_with?(path_end) }&.last&.dig(:body)
    end

    it "leaves any other id as it is, asking chi web nothing for it" do
      access, calls = scripted([202, { status: "accepted", enqueued_id: "e1" }])
      access.deliver_turn("s-1", prompt: "hi", client_id: "cli:send", images: [])
      expect(body_of(calls, "/turn")[:client_id]).to eq("cli:send")
    end
  end

  describe "a create with --bundle" do
    def spec_with(bundles)
      Samagotchi::SessionAccess::NewSession.new(prompt: "hi", idle: false, working_directory: "/x", model_name: nil, client_id: "cli:send",
                                                setup: Samagotchi::SessionAccess::SetupWords.new(bundles: bundles))
    end

    it "asks for the chi web's on_demand_bundles feature first: an older one gets nothing" do
      expect(described_class::BUNDLES_FEATURE).to eq(Samagotchi::Web::App::BUNDLES_FEATURE)
      expect(Samagotchi::Web::App::INFO_FEATURES).to include(described_class::BUNDLES_FEATURE)
      old, calls = scripted([201, { id: "new1" }], info: { app: "chi-web", version: "0.227.0", features: %w[session_commands] })
      expect { old.create(spec_with(["btw"])) }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 0\.227\.0, too old for this command/)
      expect(calls.map { |call| call[1] }).not_to include("/api/sessions")

      expect(old.create(spec_with([])).id).to eq("new1")
      expect(calls.last[2][:body]).not_to have_key(:bundles)
    end

    it "sends the names as given" do
      access, calls = scripted([201, { id: "new1" }], info: { app: "chi-web", version: "9.9.9", features: %w[session_commands on_demand_bundles] })
      access.create(spec_with(%w[btw wiki]))
      expect(calls.last[2][:body]).to include(bundles: %w[btw wiki])
    end
  end

  describe "a delete plan (chi --remote sessions delete --dry-run)" do
    it "names the feature chi web lists (Web::App::DELETE_PLAN_FEATURE), and that chi web lists it" do
      expect(described_class::DELETE_PLAN_FEATURE).to eq(Samagotchi::Web::App::DELETE_PLAN_FEATURE)
      expect(Samagotchi::Web::App::INFO_FEATURES).to include(described_class::DELETE_PLAN_FEATURE)
    end

    it "is never asked of an older chi web, whose plan lacks it for a session in no chain: update it, nothing sent" do
      old, calls = scripted([200, { chained: false, session_id: "s" }],
                            info: { app: "chi-web", version: "0.180.0", features: %w[session_commands chain_delete stop_tasks] })
      expect { old.delete_plan("s") }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 0\.180\.0, too old/)
      expect(calls.map { |method, path, _| [method, path] }).to eq([[:get, "/api/info"]])
    end

    it "reads the route's JSON as Local reads the preview's symbols: one plan, the same values" do
      session = make
      child = Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir, parent_id: session.id)
      child.save(state_dir: tmpdir)

      remote_plan = remote.delete_plan(session.id)
      local_plan = Samagotchi::SessionAccess::Local.new(state_dir: tmpdir).delete_plan(session.id)

      expect(remote_plan).to eq(local_plan)
      expect(remote_plan.link).to have_attributes(delete: [child.id], leave: [], workers: 0, links: 1, refusal: nil)
    end
  end

  describe "running background tasks (chi --remote sessions delete|archive [--stop-tasks])" do
    let(:tasks) do
      { running: [{ session_id: "s", id: "20261120120000-3f9a2c1d", command: "npm run dev" }],
        unverified: [{ session_id: "d", id: "20261001120000-0badf00d", command: "rspec" }], unreadable: [] }
    end

    it "names the feature chi web lists (Web::App::STOP_TASKS_FEATURE), and that chi web lists it" do
      expect(described_class::STOP_TASKS_FEATURE).to eq(Samagotchi::Web::App::STOP_TASKS_FEATURE)
      expect(Samagotchi::Web::App::INFO_FEATURES).to include(described_class::STOP_TASKS_FEATURE)
    end

    it "raises a 409 tasks_running as DeleteRefused or ArchiveRefused by its op, the words made here" do
      access, = scripted([409, { error: "tasks_running", reason: "tasks_running", op: "delete", session_id: "s",
                                 tasks: tasks, worker_stopped: true, message: "chi web's words" }],
                         [409, { error: "tasks_running", reason: "tasks_running", op: "archive", session_id: "s",
                                 tasks: tasks, worker_stopped: false }])

      expect { access.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect(e).to have_attributes(reason: :tasks_running, worker_stopped: true)
        expect(e.tasks.running.map(&:command)).to eq(["npm run dev"])
        expect(e.message).to eq("background tasks it started are still running: npm run dev; its delegate d's " \
                                "background tasks are still running: task 0badf00d (may still be running); its worker was stopped")
      }
      named, = scripted([409, { error: "tasks_running", op: "delete", session_id: "s", tasks: tasks, worker_stopped: true,
                                stopped_worker: "bbbb2222-0000" }])
      expect { named.delete("s", force: true) }.to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e|
        expect([e.stopped_worker, e.message]).to match(["bbbb2222-0000", a_string_ending_with("; bbbb2222's worker was stopped")])
      }
      expect { access.archive("s") }.to raise_error(Samagotchi::SessionManager::ArchiveRefused) { |e|
        expect(e.reason).to eq(:tasks_running)
        expect(e.tasks.unverified.map(&:session_id)).to eq(["d"])
      }
    end

    it "reads a continue's 409 transition_busy as SessionContinue::Refused, in chi web's words naming the holder, else its own" do
      access, = scripted([409, { error: "transition_busy", reason: "transition_busy", session_id: "abcdef12-0000",
                                 message: "session abcdef12 is being deleted; try again in a moment" }],
                         [409, { error: "transition_busy", reason: "transition_busy", session_id: "abcdef12-0000" }])

      expect { access.archive("s") }.to raise_error(Samagotchi::SessionContinue::Refused) { |e|
        expect([e.reason, e.message]).to eq([:transition_busy, "session abcdef12 is being deleted; try again in a moment"])
      }
      expect { access.archive("s") }.to raise_error(Samagotchi::SessionContinue::Refused) { |e|
        expect(e.message).to eq("session abcdef12 is busy with another change; try again in a moment")
      }
    end

    it "carries an archive's session count and every stopped worker from the 409" do
      session = make
      delegate = make
      tasks = Samagotchi::SessionManager::RunningTasks::Listing.new(
        running: [Samagotchi::SessionManager::RunningTasks::RunningTask.new(session_id: session.id, id: "task-1",
                                                                            command: "rspec")]
      )
      stopped_workers = [session.id, delegate.id]
      local = Samagotchi::SessionManager::ArchiveRefused.new(
        session.id, :tasks_running, tasks: tasks, worker_stopped: session.id, sessions: 2, stopped_workers: stopped_workers
      )
      access, = scripted([409, { error: "tasks_running", reason: "tasks_running", op: "archive", session_id: session.id,
                                 tasks: tasks.to_wire, worker_stopped: true, stopped_worker: session.id,
                                 sessions: 2, stopped_workers: stopped_workers }])

      expect { access.archive(session.id) }.to raise_error(Samagotchi::SessionManager::ArchiveRefused) { |error|
        expect(error.sessions).to eq(2)
        expect(error.stopped_workers).to eq(stopped_workers)
        expect(error.message).to eq(local.message)
      }
    end

    it "uses the single-worker archive wording when an older chi web omits stopped_workers" do
      access, = scripted([409, { error: "tasks_running", reason: "tasks_running", op: "archive", session_id: "s",
                                 tasks: { running: [], unverified: [], unreadable: [] }, worker_stopped: true }])

      expect { access.archive("s") }.to raise_error(Samagotchi::SessionManager::ArchiveRefused) { |error|
        expect(error.stopped_workers).to be_empty
        expect(error.message).to end_with("; its worker was stopped")
      }
    end

    it "sends stop_tasks (the query for a delete, the body for an archive) and reads the stopped tasks" do
      stopped = [{ session_id: "s", id: "t1", command: "npm run dev" }]
      access, calls = scripted([200, { session_id: "s", stopped: true, tasks_stopped: stopped }],
                               [200, { session_id: "s", archived: ["s"], tasks_stopped: stopped, tasks_not_stopped: [] }],
                               info: { app: "chi-web", version: "9.9.9", features: %w[session_commands stop_tasks] })

      expect(access.delete("s", force: false, stop_tasks: true)[:tasks_stopped].map(&:command)).to eq(["npm run dev"])
      expect(access.archive("s", stop_tasks: true).tasks_stopped.map(&:id)).to eq(["t1"])
      expect(calls[1]).to eq([:delete, "/api/sessions/s", { query: { force: nil, stop_tasks: true } }])
      expect(calls[2]).to eq([:post, "/api/sessions/s/archive", { body: { stop_tasks: true } }])
    end

    it "never sends --stop-tasks to an older chi web: RemoteTooOld, nothing done" do
      old, calls = scripted([200, {}])

      expect { old.delete("s", force: false, stop_tasks: true) }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld)
      expect { old.archive("s", stop_tasks: true) }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld)
      expect { old.delete_chain("s", force: false, stop_tasks: true) }.to raise_error(Samagotchi::SessionAccess::RemoteTooOld)
      expect(calls.map(&:first)).to eq([:get])
    end
  end

  describe "a bound invite (chi share --identity)" do
    let(:participant) do
      { id: "p_0000beef", session_id: "s", name: "Alex", role: "reviewer", created_at: "x", expires_at: "y",
        state: "active", cap: 2.0, queue: 3 }
    end
    let(:bound_info) { { app: "chi-web", version: "9.9.9", features: %w[session_commands bound_grants] } }

    it "names the feature chi web lists (Web::App::BOUND_FEATURE), and that chi web lists it" do
      expect(described_class::BOUND_FEATURE).to eq(Samagotchi::Web::App::BOUND_FEATURE)
      expect(Samagotchi::Web::App::INFO_FEATURES).to include(described_class::BOUND_FEATURE)
    end

    it "is never sent to a chi web without bound grants, which would ignore the identity" do
      old, calls = scripted([201, { participant: participant, token: "chp_x", link: "https://l" }],
                            info: { app: "chi-web", version: "0.119.0", features: %w[session_commands] })
      expect { old.invite("s", name: "Alex", identity: "alex@corp.test") }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, /runs chi 0\.119\.0, too old/)
      expect(calls.map(&:first)).to eq([:get])
      # An unbound invite still goes to it, as before.
      expect(old.invite("s", name: "Alex").participant.identity).to be_nil
      expect(calls.map { |method, path| [method, path] }).to include([:post, "/api/sessions/s/participants"])
    end

    it "revokes and refuses a grant that came back unbound (its link never printed)" do
      access, calls = scripted([201, { participant: participant, token: "chp_x", link: "https://l" }], [200, { revoked: [] }],
                               info: bound_info)
      expect { access.invite("s", name: "Alex", identity: "alex@corp.test") }
        .to raise_error(Samagotchi::SessionAccess::RemoteFailed, /issued p_0000beef unbound, so chi revoked it/)
      expect(calls.last.first(2)).to eq([:delete, "/api/sessions/s/participants"])
      expect(calls.last[2][:query]).to eq({ id: "p_0000beef" })
      expect(calls.find { |method, _| method == :post }[2][:body]).to include(identity: "alex@corp.test")
    end

    it "reads whether chi web's invite left the session starting; an older chi web's answer: not" do
      access, = scripted([201, { participant: participant, token: "chp_x", link: "https://l", starting: true }],
                         [201, { participant: participant, token: "chp_y", link: "https://l" }], info: bound_info)
      expect(access.invite("s", name: "Alex").starting).to be(true)
      expect(access.invite("s", name: "Alex").starting).to be(false)
    end

    it "takes the grant chi web bound, compared as the gate compares (lower case)" do
      bound = participant.merge(identity: "alex@corp.test")
      access, = scripted([201, { participant: bound, token: "chp_x", link: "https://l" }], info: bound_info)
      invitation = access.invite("s", name: "Alex", identity: " Alex@Corp.Test")
      expect(invitation.participant.identity).to eq("alex@corp.test")
    end

    it "raises the store's own refusal for 409 grants_unwritable, so chi share prints what it prints here" do
      message = "/x/participants.json can't be read (not JSON): chi won't write over it"
      access, = scripted([409, { error: "grants_unwritable", detail: message }], [409, { error: "grants_unwritable", detail: message }],
                         info: bound_info)
      expect { access.invite("s", name: "Alex") }.to raise_error(Samagotchi::Grants::Unwritable, message)
      expect { access.participants("s") }.to raise_error(Samagotchi::Grants::Unwritable, message)
    end

    it "raises the new live-audience refusal as SessionAccess::Refused" do
      message = "s: this session's worker doesn't serve participants; restart the session"
      access, = scripted([409, { error: "audience_not_served", detail: message }], info: bound_info)

      expect { access.invite("s", name: "Alex") }.to raise_error(Samagotchi::SessionAccess::Refused, message) do |error|
        expect(error.code).to eq("audience_not_served")
      end
    end

    it "reads the identity header from the owner's /api/info, nil without a proxy or from an older chi web" do
      access, = scripted([200, {}], info: bound_info.merge(proxy: { identity_header: "X-Forwarded-Email" }))
      expect(access.identity_header).to eq("X-Forwarded-Email")
      [bound_info, bound_info.merge(proxy: nil), bound_info.merge(proxy: { identity_header: nil })].each do |info|
        expect(scripted([200, {}], info: info).first.identity_header).to be_nil
      end
    end
  end

  describe "#head" do
    it "asks resolve?head=1: a continued link's newest one, as on this machine" do
      old = make
      Samagotchi::ArchiveStore.archive(old.id, state_dir: tmpdir)
      newer = make
      newer.continues = old.id
      newer.save(state_dir: tmpdir)

      expect(remote.head(old.id).to_h).to eq(id: newer.id, asked: old.id, via: :head)
      expect(transport.requests.last).to eq([:get, "/api/sessions/resolve?id=#{old.id}&head=1"])
    end

    # One with no resolve route at all failed the resolve before (RemoteTooOld).
    it "reads an older chi web's answer, which ignores head=1 ({id}), or another refusal, as the id itself (as before)" do
      older, = scripted([200, { id: "s-1" }])
      expect(older.head("s-1").to_h).to eq(id: "s-1", asked: "s-1", via: :same)

      gone, = scripted([404, { error: "not_found", detail: "no session s-1" }])
      expect(gone.head("s-1").to_h).to eq(id: "s-1", asked: "s-1", via: :same)
    end

    it "never asks for a participant: a grant is for one session" do
      participant, calls = scripted([200, { id: "other", asked: "s-1", via: "head" }])
      allow(participant).to receive(:participant?).and_return(true)

      expect(participant.head("s-1").to_h).to eq(id: "s-1", asked: "s-1", via: :pinned)
      expect(calls).to be_empty
    end
  end

  describe "the errors a refusal raises, as on this machine" do
    it "reads a stop's 409 stop_held as Busy in the stop's words, naming the new link to stop instead" do
      access, = scripted([409, { error: "stop_held", session_id: "abcdef12-0000", kind: "continue", successor_id: "n-1",
                                 message: "session abcdef12 is being continued as n-1: stop that one" }])

      expect { access.stop("abcdef12-0000", wait: 5) }.to raise_error(Samagotchi::SessionTransition::Busy) { |e|
        expect([e.kind, e.successor_id, e.message]).to eq([:continue, "n-1", "session abcdef12 is being continued as n-1: stop that one"])
      }
    end

    it "resolves a prefix on the server: an unknown one comes back as given, several raise AmbiguousId with the ids" do
      a = make(id: "abcd1111-0000-0000-0000-000000000000")
      b = make(id: "abcd2222-0000-0000-0000-000000000000")

      expect(remote.resolve_id("abcd1")).to eq(a.id)
      expect(remote.resolve_id("ffff")).to eq("ffff")
      expect { remote.resolve("ffff") }.to raise_error(Samagotchi::Session::NotFound, "no session ffff")
      expect { remote.show("ffff") }.to raise_error(Samagotchi::Session::NotFound, "no session ffff")
      expect { remote.resolve("abcd") }.to raise_error(Samagotchi::Session::AmbiguousId) { |e| expect(e.ids).to eq([a.id, b.id]) }
    end

    it "takes \"no session X\" as Session::NotFound, another 404 as its own words" do
      missing, = scripted([404, { error: "not_found", detail: "no session abc1" }])
      expect { missing.show("abc1") }.to raise_error(Samagotchi::Session::NotFound, "no session abc1") { |e| expect(e.given).to eq("abc1") }

      other, = scripted([404, { error: "not_found", detail: "no question q1" }])
      expect { other.show("abc1") }.to raise_error(ArgumentError, "no question q1") { |e| expect(e).not_to be_a(Samagotchi::Session::NotFound) }
    end

    it "raises OwnedByTUI, DeleteRefused, ArchiveRefused and RestartRefused with their own words" do
      repl = make(owner: "tui")
      live = make(owner: "worker")
      scratch = make(scratch: true)

      expect { remote.stop(repl.id, wait: 1) }.to raise_error(Samagotchi::SessionManager::OwnedByTUI, Samagotchi::SessionManager::OwnedByTUI.new(repl.id).message)
      expect { remote.delete(live.id, force: false) }
        .to raise_error(Samagotchi::SessionManager::DeleteRefused) { |e| expect([e.session_id, e.reason]).to eq([live.id, :worker_running]) }
      expect { remote.archive(scratch.id) }
        .to raise_error(Samagotchi::SessionManager::ArchiveRefused, "a scratch session is deleted when you leave; nothing to archive")
      expect { remote.restart(make.id) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |e| expect(e.reason).to eq(:not_running) }
    end

    it "carries a stop marked as its own reason, in the words of this machine's chi" do
      session = make
      Samagotchi::Session.mark_stopped(session.id, state_dir: tmpdir)

      expect { remote.restart(session.id) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |error|
        expect(error.reason).to eq(:stop_marked)
        expect(error.message).to eq(Samagotchi::SessionManager::RestartRefused.words(session.id, :stop_marked, via: remote.invocation))
        expect(error.words_for(agent: false, via: remote.invocation))
          .to end_with("start it yourself: `#{remote.invocation.resume(session.id)}`, or a message from a terminal or " \
                       "chi web on #{remote.invocation.remote}")
      }
    end

    # A person's restart starts a stopped session again; an agent's says
    # start_stopped: false (chi web takes none as a person's: the page's).
    it "sends start_stopped in the restart's body and reads was_stopped back" do
      access, calls = scripted([200, { status: "restarted", session_id: "s-1", from_version: nil, version: "0.19.0",
                                       was_stopped: true }])

      result = access.restart("s-1", start_stopped: true)
      expect(result.to_h).to eq(session_id: "s-1", from_version: nil, version: "0.19.0", was_stopped: true)
      access.restart("s-1")
      bodies = calls.select { |_m, path, _o| path.end_with?("/restart") }.map { |_m, _p, opts| opts[:body] }
      expect(bodies).to eq([{ start_stopped: true }, { start_stopped: false }])
    end

    it "carries a deleting refusal as its own reason, in the words of this machine's chi" do
      session = make(owner: Samagotchi::OwnerLock::DELETING)

      expect { remote.restart(session.id) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |error|
        expect(error.reason).to eq(:deleting)
        expect(error.message).to eq(Samagotchi::SessionManager::RestartRefused.words(session.id, :deleting))
      }
    end

    it "carries a still-stopping refusal as its own reason" do
      session = make
      allow(Samagotchi::SessionManager).to receive(:restart_session)
        .and_raise(Samagotchi::SessionManager::RestartRefused.new(session.id, :still_stopping))

      expect { remote.restart(session.id, start_stopped: true) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |error|
        expect(error.reason).to eq(:still_stopping)
        expect(error.message).to eq("session #{session.id} is still stopping; restart it again in a moment")
      }
    end

    it "carries fallback holds and prints the remote stop command" do
      session = make
      refusal = Samagotchi::SessionManager::RestartRefused.new(session.id, :fallback_held, holds: [:turn_running])
      allow(Samagotchi::SessionManager).to receive(:restart_session).and_raise(refusal)

      expect { remote.restart(session.id) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |error|
        expect(error.holds).to eq([:turn_running])
        expect(error.message).to eq(Samagotchi::SessionManager::RestartRefused.words(
          session.id, :fallback_held, nil, [:turn_running], via: remote.invocation
        ))
      }
    end

    it "carries a stopped worker's pid and names the machine to continue it on" do
      session = make
      refusal = Samagotchi::SessionManager::RestartRefused.new(session.id, :stopped, pid: 4242)
      allow(Samagotchi::SessionManager).to receive(:restart_session).and_raise(refusal)

      expect { remote.restart(session.id) }.to raise_error(Samagotchi::SessionManager::RestartRefused) { |error|
        expect([error.reason, error.pid]).to eq([:stopped, 4242])
        expect(error.message).to include("`kill -CONT 4242` on #{remote.invocation.remote}")
      }
    end

    it "asks chi web to stop with the CLI's wait, which it caps at SessionManager::STOP_WAIT" do
      session = make
      allow(Samagotchi::SessionManager).to receive(:stop_session).and_return(true)

      expect(remote.stop(session.id, wait: Samagotchi::SessionManager::STOP_WAIT)).to be(true)
      expect(Samagotchi::SessionManager).to have_received(:stop_session)
        .with(session.id, state_dir: anything, wait: Samagotchi::SessionManager::STOP_WAIT)
    end

    it "says through chi web that a crashed worker's message is kept, and nothing when it isn't" do
      session = make(status: "error")
      expect(remote.wait_reply(session.id, cursor: nil, baseline: nil, timeout: 5, turn: "t1"))
        .to have_attributes(status: :error, message_kept: nil)

      Samagotchi::SessionInbox.write_input(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), prompt: "hi", enqueued_id: "t1")
      expect(remote.wait_reply(session.id, cursor: nil, baseline: nil, timeout: 5, turn: "t1"))
        .to have_attributes(status: :error, message_kept: true)
    end

    it "shows a session as the commands read it: the file's status, folder, owner and pending question" do
      session = make(owner: "worker", status: "running")
      session.pending_question = Samagotchi::PendingQuestion.new(id: "q1", question: "Go?", options: %w[Yes No])
      session.save(state_dir: tmpdir)

      view = remote.show(session.id)
      expect(view).to have_attributes(id: session.id, status: "running", working_directory: tmpdir, model_name: "m")
      expect(view.owner).to be_worker
      expect(view.pending_question).to have_attributes(id: "q1", options: %w[Yes No])
    end
  end

  describe "a participant's token (one message per condition)", :participants_installed do
    let(:state) { File.join(tmpdir, "samagotchi", "sessions") }
    let(:grants) { Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: state)) }
    let(:session) do
      Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir).tap do |s|
        s.save(state_dir: state)
        FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: state))
      end
    end
    let(:issued) { Samagotchi::Participants.invite(grants, session_id: session.id, name: "Agent", state_dir: state) }

    def as_participant(token = issued.token)
      described_class.new(RemoteBackend.entry(token: token),
                          transport: RemoteBackend::RackTransport.new(RemoteBackend.app(state_dir: state), token: token),
                          sleeper: ->(_s) {})
    end

    it "passes the server check (the trimmed /api/info) and reads its session's brief view" do
      expect(as_participant.show(session.id)).to have_attributes(id: session.id, status: session.status)
    end

    it "raises NotPermitted on an owner's route, TokenRevoked once revoked, TokenExpired after its expiry" do
      label = RemoteBackend.entry.label
      expect { as_participant.summaries }
        .to raise_error(Samagotchi::SessionAccess::NotPermitted,
                        "#{label}: #{Samagotchi::ParticipantMessages::NOT_PERMITTED}")
      expect { as_participant.participants(session.id) }.to raise_error(Samagotchi::SessionAccess::NotPermitted)

      token = issued.token
      Samagotchi::Participants.revoke(grants, session_id: session.id, state_dir: state)
      expect { as_participant(token).show(session.id) }
        .to raise_error(Samagotchi::SessionAccess::TokenRevoked, "#{label}: this link was revoked by the session's owner")
    end

    # The participant routes chi send --wait reaches (resolve, wait/prepare
    # and wait on a turn of theirs): --turn T, or the turn -m just queued.
    it "waits on their own turn with chi send --wait --turn: a turn waiting on the owner exits 3, wait again" do
      session_dir = Samagotchi::Session.session_dir(session.id, state_dir: state)
      FileUtils.mkdir_p(File.join(session_dir, Samagotchi::SessionInbox::INPUT_DIR))
      Samagotchi::SessionInbox.write_input(session_dir, prompt: "q", client_id: "participant:#{issued.grant.id}",
                                                        author: issued.grant.author, enqueued_id: "e-1", delivery: "queue")
      app = RemoteBackend.app(state_dir: state)
      allow(app.send(:session_access)).to receive(:wait_reply)
        .and_return(Samagotchi::ReplyWait::Result.new(status: :waiting_for_answer, question: { "id" => "c1", "kind" => "continue" }))
      access = described_class.new(RemoteBackend.entry(token: issued.token),
                                   transport: RemoteBackend::RackTransport.new(app, token: issued.token), sleeper: ->(_s) {})
      wait_again = "chi --remote studio send --wait --turn e-1 #{session.id}"

      code = Samagotchi::SendCommand.new(["--wait", "--turn", "e-1", session.id[0, 8]], stdout: out, stderr: err,
                                                                                    state_dir: state, access: access).run
      expect([code, err.string]).to eq([3, "chi send: waiting for the session's owner: #{wait_again}\n"])
      json = StringIO.new
      Samagotchi::SendCommand.new(["--wait", "--format", "json", "--turn", "e-1", session.id], stdout: json, stderr: err,
                                                                                            state_dir: state, access: access).run
      expect(JSON.parse(json.string)).to eq("status" => "waiting_for_owner", "session_id" => session.id, "turn_id" => "e-1",
                                            "detail" => "waiting for the session's owner: #{wait_again}")
    end

    it "sends a participant's turn with chi send -m and names its id and the wait for it" do
      access = as_participant
      code = Samagotchi::SendCommand.new(["-m", "is step 3 right?", session.id[0, 8]], stdout: out, stderr: err,
                                                                                      state_dir: state, access: access).run

      expect(code).to eq(0), err.string
      turn = out.string[/queued as turn (\S+);/, 1]
      expect(turn).not_to be_nil
      expect(out.string).to eq("#{session.id[0, 8]}  sent (queued as turn #{turn}; " \
                               "chi --remote studio send --wait --turn #{turn} #{session.id} waits for its reply)\n")
    end

    it "uploads a participant image to chi web, then sends a turn with its ref" do
      source = File.join(tmpdir, "source")
      FileUtils.mkdir_p(File.join(source, "images"))
      FileUtils.cp(File.expand_path("fixtures/images/tiny.png", __dir__), File.join(source, "images/tiny.png"))
      transport = RemoteBackend::RackTransport.new(RemoteBackend.app(state_dir: state), token: issued.token)
      access = described_class.new(RemoteBackend.entry(token: issued.token), transport: transport, sleeper: ->(_s) {})
      allow(Samagotchi::SendCommand::Vision).to receive(:answer).and_return(Samagotchi::SendCommand::Vision::UNKNOWN)

      refs = access.upload_images(session.id, [{ file: "images/tiny.png", name: "tiny.png" }], from: source)
      turn = access.deliver_turn(session.id, prompt: "What is in this picture?", client_id: "participant:spec",
                                                  images: refs)

      expect(turn.status).to eq(:accepted)
      expect(transport.requests).to include(
        [:post, "/api/sessions/#{session.id}/images?name=tiny.png"],
        [:post, "/api/sessions/#{session.id}/turn"]
      )
    end

    it "waits on the review turn chi send --wait -m queued, a running session too (no owner's busy check)" do
      session.status = Samagotchi::Session::STATUS_RUNNING
      session.save(state_dir: state)
      app = RemoteBackend.app(state_dir: state)
      allow(app.send(:session_access)).to receive(:wait_reply).and_return(Samagotchi::ReplyWait::Result.new(status: :done, text: "yes"))
      access = described_class.new(RemoteBackend.entry(token: issued.token),
                                   transport: RemoteBackend::RackTransport.new(app, token: issued.token), sleeper: ->(_s) {})

      code = Samagotchi::SendCommand.new(["--wait", "-m", "is step 3 right?", session.id], stdout: out, stderr: err,
                                                                                          state_dir: state, access: access).run

      expect([code, out.string]).to eq([0, "yes\n"]), err.string
      turn = err.string[/queued as turn (\S+)\)/, 1]
      expect(turn).not_to be_nil
      expect(app.send(:session_access)).to have_received(:wait_reply).with(session.id, hash_including(turn: turn, queued: false))
    end

    it "words each code once, whatever the route, in the server's own words (ParticipantMessages)" do
      label = RemoteBackend.entry.label
      messages = Samagotchi::ParticipantMessages
      {
        [401, "token_expired"] => [Samagotchi::SessionAccess::TokenExpired, messages::TOKEN_EXPIRED],
        [401, "token_revoked"] => [Samagotchi::SessionAccess::TokenRevoked, messages::TOKEN_REVOKED],
        [401, "token_outdated"] => [Samagotchi::SessionAccess::TokenOutdated, messages::TOKEN_OUTDATED],
        [401, "token_bound"] => [Samagotchi::SessionAccess::TokenBound, messages::TOKEN_BOUND],
        [403, "not_permitted"] => [Samagotchi::SessionAccess::NotPermitted, messages::NOT_PERMITTED],
        [429, "too_many_turns"] => [Samagotchi::SessionAccess::TooManyTurns, messages::TOO_MANY_TURNS],
        [429, "cap_reached"] => [Samagotchi::SessionAccess::CapReached, messages::CAP_REACHED],
        [401, "unauthorized"] => [Samagotchi::SessionAccess::AuthRefused, "the token was refused"]
      }.each do |(status, code), (klass, words)|
        remote, = scripted([status, { error: code, detail: "server words" }])
        expect { remote.summaries }.to raise_error(klass) { |e| expect(e.message).to start_with("#{label}: #{words}") }
      end
      expect(Samagotchi::SessionAccess::TokenExpired.ancestors).to include(Samagotchi::SessionAccess::AuthRefused)
      expect(Samagotchi::Web::ParticipantAccess::ENDED)
        .to eq(revoked: ["token_revoked", messages::TOKEN_REVOKED], expired: ["token_expired", messages::TOKEN_EXPIRED],
               outdated: ["token_outdated", messages::TOKEN_OUTDATED])
    end
  end

  describe "a wait" do
    let(:baseline) { Samagotchi::ReplyWait::Baseline.new(messages: 0) }

    it "asks again after each slice that timed out, and after chi web stopped mid-wait, until the answer" do
      access, calls = scripted([200, { status: "timeout" }], [503, { error: "server_stopping" }],
                               [200, { status: "done", text: "hi", parent_strategy: { name: "standard", allowed: ["read"], origin: "session" } }])

      result = access.wait_reply("s1", cursor: nil, timeout: nil, baseline: baseline)

      expect(result).to have_attributes(status: :done, text: "hi")
      expect(calls.count { |_m, path, _o| path == "/api/sessions/s1/wait" }).to eq(3)
      expect(calls.last[2][:body]).to include(timeout: described_class::WAIT_SLICE)
      expect(access.parent_strategy("s1")).to have_attributes(name: "standard", allowed: ["read"], origin: :session)
    end

    it "asks for no more than the time left of its own --timeout, and times out itself" do
      # Each slice takes 30 s of a clock the spec moves: a 45 s --timeout is
      # asked as 30 s, then the 15 s left, then it times out without asking.
      now = 1000.0
      access, calls = scripted([200, { status: "timeout" }], clock: -> { now },
                                                             on_call: ->(path) { now += 30 if path.end_with?("/wait") })

      expect(access.wait_reply("s1", cursor: nil, timeout: 45, baseline: baseline).status).to eq(:timeout)
      expect(calls.drop(1).map { |_m, _p, o| o[:body][:timeout] }).to eq([30.0, 15.0])
    end

    it "holds a parent to the strictest strategy before any wait said the server's" do
      expect(remote.parent_strategy("s1").name).to eq("hard")
    end

    # Each slice is a fresh ReplyWait on the server and nothing goes from
    # one to the next: the wait binds the running turn's id, so a dead
    # worker's turn settled between two slices ends it as on this machine.
    it "ends canceled (worker_stopped) on a settle between two slices, not at its timeout" do
      stub_const("#{described_class}::WAIT_SLICE", 0.2)
      session = make(status: "running")
      session.last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: "2026-10-04T10:00:00.000+00:00")
      session.interrupted_turn = Samagotchi::InterruptedTurn.new(started_at: Time.now.iso8601(3), iteration: 2,
                                                                 enqueued_id: "wake-0123456789abcdef")
      session.save(state_dir: tmpdir)
      base = Samagotchi::ReplyWait.baseline_of(session)
      slices = []
      settling = lambda do |method, path, **opts|
        reply = transport.call(method, path, **opts)
        next reply unless path.end_with?("/wait")

        slices << [opts[:body].key?(:running_look), reply.json["status"]]
        if slices.size == 1 # the worker died in it; the next one settles it before the second slice
          s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
          Samagotchi::TurnCheckpoint.settle(s, session_dir: Samagotchi::Session.session_dir(s.id, state_dir: tmpdir))
          s.save(state_dir: tmpdir)
        end
        reply
      end
      access = described_class.new(RemoteBackend.entry, transport: settling, sleeper: ->(_s) {})

      result = access.wait_reply(session.id, cursor: nil, timeout: 5, baseline: base, turn: "wake-0123456789abcdef")

      expect(result.to_h).to include(status: :no_reply, outcome: "canceled", cancel_reason: "worker_stopped")
      expect(slices).to eq([[false, "timeout"], [false, "no_reply"]])
    end
  end

  describe "chi send through a Remote" do
    let(:folder) { File.join(tmpdir, "proj").tap { |dir| FileUtils.mkdir_p(dir) } }
    let(:spawned) { [] }

    before do
      allow(Samagotchi::SessionManager).to receive(:spawn_session) do |**kwargs|
        spawned << kwargs
        Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: folder).tap { |s| s.save(state_dir: tmpdir) }
      end
      allow(Samagotchi::SessionConfig).to receive(:availability)
        .and_return(Samagotchi::SessionConfig::Availability.new(offered: { "cost-cap" => ["cap"] }, notes: {}))
    end

    def send_command(*argv, access: remote)
      Samagotchi::SendCommand.new(argv, stdout: out, stderr: err, state_dir: tmpdir, access: access).run
    end

    it "--new starts the same session as on this machine: its folder, model and setup flags as typed" do
      flags = ["--new", "--dir", folder, "--model", "m2", "--toolkit", "lean", "--tool", "delegate", "--no-tool", "web_fetch",
               "--thinking", "high", "--llm-context", "stale,forget", "--llm-context-budget", "64k", "--llm-context-cut", "budget",
               "--set", "recap.enabled=off", "--set", "cost-cap.cap=3", "--parent-answers", "hard", "-m", "hi"]
      expect(send_command(*flags, access: nil)).to eq(0), err.string
      expect(send_command(*flags)).to eq(0), err.string

      here, there = spawned
      expect(there[:setup]).to eq(here[:setup])
      expect(there.slice(:prompt, :working_directory, :model_name)).to eq(here.slice(:prompt, :working_directory, :model_name))
    end

    it "--new needs --dir as an absolute path there, and a bad flag value is the server's usage error (exit 2)" do
      expect(send_command("--new", "-m", "hi")).to eq(2)
      # One line, not the whole usage after it.
      expect(err.string).to eq("chi send: --new on studio needs --dir: a folder there (see chi send --help)\n")
      err.truncate(0)
      err.rewind
      expect(send_command("--new", "--dir", "proj", "-m", "hi")).to eq(2)
      expect(err.string).to eq("chi send: --dir is a folder on studio: give its absolute path (see chi send --help)\n")
      expect(send_command("--new", "--dir", File.join(tmpdir, "gone"), "-m", "hi")).to eq(2)
      expect(err.string).to include("not a folder: #{File.join(tmpdir, "gone")}")
      expect(send_command("--new", "--dir", folder, "--set", "nope.x=1", "-m", "hi")).to eq(2)
      expect(err.string).to include("no installed bundle nope")
      expect(spawned).to be_empty
    end

    it "refuses a --model whose host isn't configured there as it does here: one line, exit 1" do
      unknown = "unknown host 'gone' in model 'gone:org/model'; the configured hosts are main"
      allow(Samagotchi::SessionManager).to receive(:spawn_session).and_raise(Samagotchi::ModelProfile::UnknownHost, unknown)

      lines = [nil, remote].map do |access|
        err.truncate(0)
        err.rewind
        [send_command("--new", "--dir", folder, "--model", "gone:org/model", "-m", "hi", access: access), err.string]
      end
      expect(lines).to eq([[1, "chi send: could not start a session: #{unknown}\n"]] * 2)
    end

    it "warns of a --parent-answers looser than the server's config.yml, in its words" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("guardrails.parent_answers").and_return("standard")

      expect(send_command("--new", "--dir", folder, "--parent-answers", "soft", "-m", "hi")).to eq(0), err.string
      expect(err.string).to include("chi send: warning: --parent-answers soft is looser than config.yml's guardrails.parent_answers: standard")
    end

    it "is refused per target when a target's turn route refuses a loosening /parent-answers; the others take it" do
      a = make
      b = make
      b.parent_answers = "standard"
      b.save(state_dir: tmpdir)
      allow(Samagotchi::SessionManager).to receive(:resume_session)

      expect(send_command("-m", "/parent-answers soft", a.id, b.id)).to eq(1)
      expect(out.string.lines).to eq(["#{a.id[0, 8]}  sent (started its worker)\n",
                                      "#{b.id[0, 8]}  refused: #{Samagotchi::ParentAnswersCommand::REFUSED}\n"])
    end

    it "names the remote when it can't be reached, in the line and the JSON" do
      down = described_class.new(RemoteBackend.entry, transport: lambda { |*_a, **_o|
        raise Samagotchi::SessionAccess::RemoteFailed, "remote studio (http://192.0.2.10:4567): connection refused"
      })

      expect(send_command("--wait", "--format", "json", "-m", "x", "abcd", access: down)).to eq(1)
      expect(JSON.parse(out.string)).to include("status" => "error", "detail" => "remote studio (http://192.0.2.10:4567): connection refused")
    end
  end

  describe "chi sessions list through a Remote" do
    def list(*argv)
      Samagotchi::SessionsCommand.new(["list", *argv], stdout: out, stderr: err, access: remote).run
    end

    it "lists every project's sessions by default, and --scope=project only with --cwd, a folder there" do
      make

      expect(with_env("CI" => nil, "SAMAGOTCHI_ENV" => "test") { list("--format", "tsv") }).to eq(0), err.string
      expect(out.string.lines.size).to eq(1)
      expect(list("--scope=project")).to eq(2)
      expect(err.string).to include("--scope=project on a remote needs --cwd: a folder there")
    end
  end

  describe "chi peer through a Remote (chi web's …/peers routes)" do
    it "says the say on the server, which waits: the request's read timeout covers the wait" do
      said = { status: "received", serial: 12, receipt: { serial: 12, state: "woke", turn: "t", at: "x" }, earlier: [[10, "paused"]] }
      access, calls = scripted([200, said])
      result = access.peer_say("s-1", "claude", text: "hi", summary: "s", wake: true, re: "s-ab", wait: 8)
      expect(result.line("claude")).to eq("#12 received · woke chi · also held: #10 (paused)")
      method, path, opts = calls.last
      expect([method, path]).to eq([:post, "/api/sessions/s-1/peers/claude/say"])
      expect(opts[:body]).to eq(text: "hi", summary: "s", wake: true, re: "s-ab", wait: 8)
      expect(opts[:read_timeout]).to be >= 8 + 30
      expect(Samagotchi::SessionAccess::HTTPTransport::READ_TIMEOUT).to be > 8
    end

    it "reads a refused say (409) and a gone session (404) as PeerSay refusals" do
      access, = scripted([409, { status: "continued", next_id: "n-1" }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: true, re: nil).line("claude"))
        .to eq("this session was continued as n-1: say it there")
      access, = scripted([404, { error: "not_found", detail: "no session s-1" }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: true, re: nil).status).to eq(:gone)
    end

    it "reads an in-flight continued say and pair, and a busy one" do
      access, = scripted([409, { status: "continued", next_id: "n-1", in_flight: true }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: true, re: nil).line("claude"))
        .to eq("this session is being continued as n-1: say it again in a moment")
      access, = scripted([409, { status: "busy", detail: "this session is busy with another change; try again in a moment" }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: true, re: nil).status).to eq(:busy)

      access, = scripted([409, { status: "continued", next_id: "n-1", in_flight: true }])
      expect(access.peer_pair("s-1", "claude", address: nil, from: nil))
        .to have_attributes(status: :continued, next_id: "n-1", in_flight: true)
      access, = scripted([409, { status: "busy", detail: "…" }])
      expect(access.peer_pair("s-1", "claude", address: nil, from: nil).status).to eq(:busy)
    end

    it "reads the chain's live link a continued pair, unpair and say went to; an older chi web names none" do
      head = "7b2d41aa-0000-4000-8000-000000000000"
      access, = scripted([200, { status: "paired", forwarded_to: head,
                                 link: { peer: "claude", address: "a", paired_at: "2026-11-24T10:00:00Z", from: nil } }])
      expect(access.peer_pair("s-1", "claude", address: "a", from: nil).forwarded_to).to eq(head)
      access, = scripted([200, { unpaired: true, forwarded_to: head }])
      expect(access.peer_unpair("s-1", "claude")).to eq(Samagotchi::PeerUnpaired.new(unpaired: true, forwarded_to: head))
      access, = scripted([200, { status: "received", serial: 3, forwarded_to: head }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: false, re: nil).line("claude"))
        .to eq("#3 received · no answer from chi yet · session continued as 7b2d41aa: answer there")

      access, = scripted([200, { status: "received", serial: 3, forwarded_to: "not an id" }])
      expect(access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: false, re: nil).line("claude"))
        .to eq("#3 received · no answer from chi yet")
      access, = scripted([200, { unpaired: true }])
      expect(access.peer_unpair("s-1", "claude").forwarded_to).to be_nil
    end

    it "pairs, refuses an old worker, unpairs and lists" do
      access, calls = scripted([200, { status: "paired", link: { peer: "claude", address: "a", paired_at: "2026-11-24T10:00:00Z", from: nil } }])
      expect(access.peer_pair("s-1", "claude", address: "a", from: nil).link.address).to eq("a")
      expect(calls.last.first(2)).to eq([:post, "/api/sessions/s-1/peers/claude/pair"])

      access, = scripted([409, { status: "old_worker" }])
      expect(access.peer_pair("s-1", "claude", address: nil, from: nil).status).to eq(:old_worker)

      access, calls = scripted([200, { unpaired: true }])
      expect(access.peer_unpair("s-1", "claude")).to eq(Samagotchi::PeerUnpaired.new(unpaired: true))
      expect(calls.last.first(2)).to eq([:delete, "/api/sessions/s-1/peers/claude"])

      access, = scripted([200, { exchanges: [], peers: [{ name: "claude", label: "Claude", messages: [{ serial: 1, wake: true }] }] }])
      expect(access.peer_list("s-1").map { |peer| [peer.name, peer.messages.map(&:serial)] }).to eq([["claude", [1]]])
    end

    it "pairs and says through chi web's routes in this process, the line the server built" do
      session = make
      session.messages = [{ role: "user", content: "hi" }]
      session.save(state_dir: tmpdir)
      allow(Samagotchi::SessionManager).to receive(:start_for_inbox).and_return(:woken)
      expect(remote.peer_pair(session.id, "claude", address: nil, from: "spec").status).to eq(:paired)
      said = remote.peer_say(session.id, "claude", text: "hi", summary: nil, wake: true, re: nil, wait: 0)
      expect(said.line("claude")).to eq("#1 received · no answer from chi yet")
      expect(remote.peer_list(session.id).first.messages.map(&:serial)).to eq([1])
      expect(remote.peer_unpair(session.id, "claude").unpaired).to be(true)
    end

    it "says an older chi web has no chi peer" do
      access, = scripted([404, { error: "not_found", detail: "not found: /api/sessions/s-1/peers/claude/say" }])
      expect { access.peer_say("s-1", "claude", text: "hi", summary: nil, wake: true, re: nil) }
        .to raise_error(Samagotchi::SessionAccess::RemoteTooOld, "chi web on #{RemoteBackend.entry.name} is older: it has no chi peer (update chi there: chi update)")
    end
  end
end
