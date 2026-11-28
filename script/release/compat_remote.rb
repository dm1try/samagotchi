# frozen_string_literal: true

require "fileutils"
require "json"
require "tmpdir"
require "uri"
require_relative "compat_wire"

# The compat corpus's remote samples (spec/compat/<version>/wire/remote/):
# what chi web answers chi --remote (SessionAccess::Remote), recorded at
# release time from a real Web::App over a fixed state folder (#with_state:
# session files, an output file, owner locks, a chain, a pairing; no worker,
# no Bridge), so the next release's Remote is checked against this one's
# answers and this one's requests against the next chi web's
# (spec/compat/remote_readers_spec.rb). Not shipped; called by
# ReleaseTools.write_compat_wire! (docs/releasing.md).
#
# Each file is one exchange, {method, path, query, request, status, reply}:
# the request as today's Remote made it (#drive), the reply as chi web sent
# it, both made deterministic (CompatWire.normalise; #pin).
module CompatRemote
  # The idle session (its reply, its peer) and a prefix only it has.
  ID = CompatWire::SESSION_ID
  PREFIX = "compat-w"
  # A prefix every sample session has (resolve's 400 ambiguous_id).
  AMBIGUOUS = "compat"
  # An archived link and its saved successor (resolve?head=1's via: head).
  OLD_ID = "compat-old"
  HEAD_ID = "compat-head"
  # A session running a turn its worker holds (wait/prepare busy: 409).
  BUSY_ID = "compat-busy"
  # A session whose background task's record can't be read (a delete's 409 tasks_running).
  TASKS_ID = "compat-tasks"
  TASK_ID = "20260101000000-c0ffee00"
  # An id no session has (show's 404 not_found).
  MISSING_ID = "compat-missing"
  MODEL = "compat:model"
  PEER = "claude"
  PEER_ADDRESS = "http://127.0.0.1:4321"
  ENQUEUED_ID = CompatWire::ENQUEUED_ID
  # The time the reply's file, the turn's end and the pairing are named by.
  AT = Time.utc(2026, 1, 1)
  LAN_IP = "192.0.2.10"
  CLIENT_IP = "192.0.2.20"
  TOKEN = "compat-token"
  # The recorded exchanges, in the order #drive makes them.
  CALLS = %w[info resolve resolve_ambiguous resolve_head show show_missing summaries wait_prepare wait busy
             delete_plan peers tasks_running].freeze
  DIR = "remote"
  # Each relative to wire/.
  FILES = CALLS.map { |name| File.join(DIR, "#{name}.json") }.freeze
  # The sessions' working directory under the recording's temp folder (a
  # list row names its folder by its base name).
  FOLDER = File.basename(CompatWire::CWD)
  # GET /api/info's process facts (its pid, chi web's own folder), pinned.
  INFO_PINS = { "pid" => CompatWire::FIXED_NUMBER, "cwd" => CompatWire::CWD }.freeze

  # The Remote constants naming the features its commands require of a chi
  # web (Remote#require_feature!).
  REQUIRED_FEATURES = %w[FEATURE ATTACH_FEATURE BOUND_FEATURE CHAIN_DELETE_FEATURE STOP_TASKS_FEATURE
                         DELETE_PLAN_FEATURE].freeze

  class Error < CompatWire::Error; end

  module_function

  # Record the samples into +dir+/remote/ (made), as +version+ wrote them.
  # @return [Array<String>] the files
  # @raise [Error] a sample names the recording's machine (CompatWire.machine_path)
  def record!(dir, version:)
    serve do |transport, roots|
      drive(remote(transport), transport)
      transport.exchanges.each do |name, exchange|
        write(File.join(dir, DIR, "#{name}.json"), pin(name, exchange, version: version, roots: roots))
      end
    end
    file, word = CompatWire.machine_path(dir, FILES)
    raise Error, "compat remote: #{file} names the recording's machine (#{word}): pin it in CompatRemote.pin" if file

    FILES.map { |name| File.join(dir, name) }
  end

  # Today's chi web over the fixed state (#with_state) in a temp folder,
  # with no user state (CompatWire.with_isolated_env), for the block: a
  # RackTransport to it and the folders a reply names it by (CompatWire.
  # normalise's roots: longest first, the temp folder is inside its
  # realpath, /private/var/… on macOS).
  def serve
    load_chi
    Dir.mktmpdir("chi-compat-remote-") do |tmp|
      CompatWire.with_isolated_env(tmp) do
        with_state(tmp) do |state_dir|
          cwd = File.join(tmp, FOLDER)
          roots = [cwd, tmp].flat_map { |root| [root, File.realpath(root)] }.uniq.sort_by { |root| -root.length }
          yield RackTransport.new(app(state_dir, start_dir: cwd)), roots
        end
      end
    end
  end

  # Today's chi web over +state_dir+, in LAN mode (each request passes the
  # token gate as a laptop's does).
  def app(state_dir, start_dir:)
    Samagotchi::Web::App.new(manager: Samagotchi::SessionManager, state_dir: state_dir, bridge_wait_timeout: 0,
                             wait_poll_interval: 0.01, lan: { ip: LAN_IP, token: TOKEN }, start_dir: start_dir)
  end

  def entry = Samagotchi::Remotes::Entry.new(name: "compat", url: "http://#{LAN_IP}:4567", token: TOKEN)

  # A Remote on +transport+ whose clock stands still: a wait's request
  # (its timeout: the time left) is the same in every run.
  def remote(transport)
    load_chi
    Samagotchi::SessionAccess::Remote.new(entry, transport: transport, sleeper: ->(_seconds) {}, clock: -> { 0.0 })
  end

  # Each CALLS exchange through +remote+'s real methods, exactly one
  # request each (+transport+ counts them), its refusal rescued as the
  # error Remote raises. A call that answers otherwise raises: the recording
  # would hold the wrong sample.
  # @return [Hash{String => Object}] what each call returned or raised
  def drive(remote, transport)
    results = {}
    call = lambda do |name, &block|
      before = transport.count
      results[name] = block.call
      made = transport.count - before
      raise Error, "compat remote: #{name} made #{made} requests, not 1" unless made == 1
    end
    # The first check asks GET /api/info; the rest read its features.
    features = REQUIRED_FEATURES.map { |name| Samagotchi::SessionAccess::Remote.const_get(name) }
    call.call("info") { features.each { |feature| remote.require_feature!(feature) } }
    call.call("resolve") { remote.resolve_id(PREFIX) }
    call.call("resolve_ambiguous") { refused(Samagotchi::Session::AmbiguousId) { remote.resolve_id(AMBIGUOUS) } }
    call.call("resolve_head") { remote.head(OLD_ID) }
    call.call("show") { remote.show(ID) }
    call.call("show_missing") { refused(Samagotchi::Session::NotFound) { remote.show(MISSING_ID) } }
    call.call("summaries") { remote.summaries }
    call.call("wait_prepare") { remote.prepare_wait(ID, turn: ENQUEUED_ID) }
    start = results["wait_prepare"]
    call.call("wait") { remote.wait_reply(ID, cursor: start.cursor, baseline: start.baseline, turn: ENQUEUED_ID, timeout: 1) }
    call.call("busy") { remote.busy(BUSY_ID, queue: false) }
    call.call("delete_plan") { remote.delete_plan(ID) }
    call.call("peers") { remote.peer_list(ID) }
    call.call("tasks_running") do
      refused(Samagotchi::SessionManager::DeleteRefused) { remote.delete(TASKS_ID, force: true) }
    end
    results
  end

  # The error +klass+ the block raised; raises when it returned instead.
  def refused(klass)
    value = yield
    raise Error, "compat remote: expected #{klass}, got #{value.inspect}"
  rescue klass => e
    e
  end

  # The fixed state the samples are read from, under +tmp+/sessions, for the
  # block (the owner locks held while it runs):
  # - ID: idle, its turn (ENQUEUED_ID) ended at AT with its reply file, a
  #   live worker's lock, a pairing with PEER;
  # - OLD_ID archived, HEAD_ID continuing it (saved);
  # - BUSY_ID running, a worker's lock;
  # - TASKS_ID: a task_create whose task.json doesn't parse (unreadable).
  # Nothing in it changes while the block runs: every request reads it.
  def with_state(tmp)
    load_chi
    state_dir = File.join(tmp, "sessions")
    cwd = File.join(tmp, FOLDER)
    FileUtils.mkdir_p([state_dir, cwd])
    stamp = AT.utc.iso8601
    last_turn = Samagotchi::LastTurn.new(outcome: "completed", ended_at: stamp, seconds: 1.0, enqueued_id: ENQUEUED_ID)
    save(state_dir, ID, cwd, messages: [{ role: "user", content: CompatWire::PROMPT },
                                        { role: "assistant", content: CompatWire::ANSWER }], last_turn: last_turn)
    session_dir = Samagotchi::Session.session_dir(ID, state_dir: state_dir)
    Samagotchi::SessionInbox.write_output(session_dir, CompatWire::ANSWER, enqueued_id: ENQUEUED_ID, now: AT)
    Samagotchi::PeerMailbox.pair(ID, PEER, address: PEER_ADDRESS, from: "compat", state_dir: state_dir, now: AT)

    save(state_dir, OLD_ID, cwd)
    Samagotchi::ArchiveStore.archive(OLD_ID, state_dir: state_dir)
    save(state_dir, HEAD_ID, cwd, continues: OLD_ID)

    save(state_dir, BUSY_ID, cwd, status: Samagotchi::Session::STATUS_RUNNING,
                                  messages: [{ role: "user", content: CompatWire::PROMPT }])

    save(state_dir, TASKS_ID, cwd, messages: [{ role: "tool_response", content: "[task_create]\ntask_id: #{TASK_ID}" }])
    task_dir = File.join(cwd, Samagotchi::TaskFiles::TASKS_DIR, TASK_ID)
    FileUtils.mkdir_p(task_dir)
    File.write(File.join(task_dir, Samagotchi::TaskFiles::METADATA_FILENAME), "{ not a task record")

    locks = [ID, BUSY_ID].map do |id|
      Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(id, state_dir: state_dir), kind: "worker", wait: 0) or
        raise Error, "compat remote: #{id}'s owner lock is held"
    end
    SpawnGuard.on { yield state_dir }
  ensure
    locks&.each(&:release)
  end

  # Saved at AT plus a second per session saved before it: the lists'
  # order (updated_at, newest first) is the same in every recording.
  def save(state_dir, id, cwd, **attrs)
    at = AT + Dir.glob(File.join(state_dir, "*#{Samagotchi::SessionPaths::FILE_EXT}")).size
    Samagotchi::Session.new(id: id, mode: "assist", model_name: MODEL, working_directory: cwd, created_at: CompatWire::STAMP,
                            updated_at: CompatWire::STAMP, messages: [], **attrs).save(state_dir: state_dir, now: at)
  end

  # +exchange+ made deterministic: CompatWire.normalise, then GET
  # /api/info's process facts (INFO_PINS).
  def pin(name, exchange, version:, roots:)
    shown = CompatWire.normalise(exchange, version: version, roots: roots)
    shown["reply"] = shown["reply"].merge(INFO_PINS.slice(*shown["reply"].keys)) if name == "info" && shown["reply"].is_a?(Hash)
    shown
  end

  # The key a request is answered by: its method, path, query (sorted,
  # strings) and body (CompatWire.normalise's canonical form), so busy's
  # prepare and the wait's are told apart.
  def key(method, path, query, request)
    [method.to_s.upcase, path, canonical_query(query), CompatWire.normalise(request, version: "")]
  end

  def canonical_query(query)
    (query || {}).compact.to_h { |name, value| [name.to_s, value.to_s] }.sort.to_h
  end

  def write(path, data)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "#{JSON.pretty_generate(data)}\n")
  end

  def load_chi
    CompatWire.load_chi
    require "rack/mock"
    require "samagotchi/web/app"
    require "samagotchi/session_manager"
    require "samagotchi/session_access/remote"
    require "samagotchi/remotes"
    require "samagotchi/archive_store"
    require "samagotchi/peer_mailbox"
    require "samagotchi/task_files"
    require "samagotchi/last_turn"
  end

  # chi web's answers to a Remote through App#call (no socket), each kept
  # by the CALLS name #drive is on: LAN mode's Host, another peer's address,
  # the Bearer token, as a laptop's chi --remote sends them.
  class RackTransport
    attr_reader :exchanges, :count

    def initialize(app)
      @app = app
      @exchanges = {}
      @count = 0
    end

    def call(method, path, query: nil, body: nil, raw: nil, content_type: nil, read_timeout: nil)
      _ = [read_timeout, content_type]
      raise Error, "compat remote: a raw body (#{path}) isn't recorded" if raw

      params = query&.compact
      target = params && !params.empty? ? "#{path}?#{URI.encode_www_form(params)}" : path
      env = { "HTTP_HOST" => "#{LAN_IP}:4567", "REMOTE_ADDR" => CLIENT_IP, method: method.to_s.upcase,
              "HTTP_AUTHORIZATION" => "Bearer #{TOKEN}" }
      env.merge!(input: JSON.generate(body), "CONTENT_TYPE" => "application/json") if body
      status, _headers, chunks = @app.call(Rack::MockRequest.env_for(target, env))
      text = +""
      chunks.each { |chunk| text << chunk }
      chunks.close if chunks.respond_to?(:close)
      reply = Samagotchi::SessionAccess::HTTPTransport::Reply.of(status, text)
      keep(method, path, params, body, reply)
      reply
    end

    private

    def keep(method, path, params, body, reply)
      name = CALLS[@count] or raise Error, "compat remote: a request past the recorded calls (#{method} #{path})"
      @count += 1
      if name == "wait" && reply.json.is_a?(Hash) && reply.json["status"] != "done"
        raise Error, "compat remote: the wait answered #{reply.status} #{reply.body[0, 200]}, not done"
      end

      @exchanges[name] = { "method" => method.to_s.upcase, "path" => path, "query" => CompatRemote.canonical_query(params),
                           "request" => body && JSON.parse(JSON.generate(body)), "status" => reply.status, "reply" => reply.json }
    end
  end

  # Refuses a worker start while a recording runs (SessionManager's spawn
  # path, and spawn_worker_for_session, the one place every start goes
  # through): a route that would start one isn't reading the fixed state.
  # Each method is SessionManager's own singleton method only while the
  # block runs, removed after (its part's comes back untouched, so a spec's
  # stub is still checked against the real signature). The start raises,
  # and #on raises again after its block, so a route that answers the error
  # as a 500 (or rescues it) still fails the recording.
  module SpawnGuard
    METHODS = %i[spawn_session resume_session wake_for_report start_for_inbox spawn_worker_for_session].freeze

    module_function

    def on
      @started = []
      manager = Samagotchi::SessionManager.singleton_class
      taken = METHODS.select { |name| own?(manager, name) }
      raise Error, "compat remote: SessionManager.#{taken.join(", ")} already replaced (a stub?)" unless taken.empty?

      METHODS.each do |name|
        manager.define_method(name) { |*_args, **_options| SpawnGuard.started(name) }
      end
      manager.send(:private, :spawn_worker_for_session)
      value = yield
      refuse!
      value
    rescue StandardError
      refuse!
      raise
    ensure
      METHODS.each { |name| manager.send(:remove_method, name) if own?(manager, name) } if taken && taken.empty?
    end

    def own?(manager, name) = manager.method_defined?(name, false) || manager.private_method_defined?(name, false)

    def started(name)
      @started << name
      raise Error, "compat remote: chi web started a worker (#{name})"
    end

    def refuse!
      raise Error, "compat remote: chi web started a worker (#{@started.uniq.join(", ")})" unless @started.empty?
    end
  end
end
