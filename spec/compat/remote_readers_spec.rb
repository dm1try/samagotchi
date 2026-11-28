# frozen_string_literal: true

require "spec_helper"
require "json"
require "tmpdir"
require_relative "../../script/release/compat_remote"

# What another chi version's chi web answered chi --remote (the corpus's
# wire/remote/: CompatRemote), both ways across the version skew:
# - today's SessionAccess::Remote reads an older chi web's answers: each
#   recorded reply served by its request (method, path, query, body), the
#   values asserted exactly, so a parser's silent fallback (head's :same,
#   a nil field, a generic RemoteFailed) fails;
# - today's chi web answers an older chi --remote: each recorded request
#   sent to today's Web::App over the same fixed state, the status the
#   same and every key the old reply had still there with its JSON type
#   (values may change; a new key is fine).
# Canned replies check parsing only: a request field an older chi web
# ignores stays a feature flag's (docs/internals/remote-sessions.md).
RSpec.describe "the recorded remote samples" do
  let(:compat_root) { __dir__ }
  # The last release whose corpus has no wire/remote/: a later one must hold it.
  let(:remote_after) { Gem::Version.new("0.192.0") }

  # The recorded exchanges of +dir+ (a wire/ folder), served by request;
  # an unrecorded one is an older chi web's 404 for a route it lacks
  # (Remote#missing_route?), kept in +misses+.
  class RemoteCorpusTransport
    attr_reader :count, :misses

    def initialize(dir)
      @replies = CompatRemote::FILES.to_h do |name|
        exchange = JSON.parse(File.read(File.join(dir, name)))
        [CompatRemote.key(exchange["method"], exchange["path"], exchange["query"], exchange["request"]), exchange]
      end
      # Two files of one request would answer only one of them.
      raise ArgumentError, "#{dir}: two recorded exchanges share a request" if @replies.size < CompatRemote::FILES.size

      @count = 0
      @misses = []
    end

    def call(method, path, query: nil, body: nil, **)
      @count += 1
      request = body && JSON.parse(JSON.generate(body))
      exchange = @replies[CompatRemote.key(method, path, query, request)]
      unless exchange
        @misses << [method, path, query, request]
        return reply(404, { error: "not_found", detail: "not found: #{path}" })
      end

      reply(exchange.fetch("status"), exchange.fetch("reply"))
    end

    private

    def reply(status, json) = Samagotchi::SessionAccess::HTTPTransport::Reply.of(status, JSON.generate(json))
  end

  # The newest corpus before the current version (as readers_spec picks it).
  def corpus_version
    versions = Dir.children(compat_root).select { |name| File.directory?(File.join(compat_root, name)) && Gem::Version.correct?(name) }
    current = Gem::Version.new(Samagotchi::VERSION)
    previous = versions.select { |version| Gem::Version.new(version) < current }
    candidates = previous.empty? ? versions.select { |version| Gem::Version.new(version) <= current } : previous
    candidates.max_by { |version| Gem::Version.new(version) }
  end

  # The newest previous corpus's wire/ (skips while it has no remote/).
  def previous_wire
    version = corpus_version
    wire = File.join(compat_root, version, "wire")
    unless File.directory?(File.join(wire, CompatRemote::DIR))
      expect(Gem::Version.new(version)).to be <= remote_after, "#{version}'s corpus has no wire/remote/"
      skip "#{version}'s corpus is from before remote samples (#{remote_after} and before)"
    end
    [wire, version]
  end

  def recorded(dir, name) = JSON.parse(File.read(File.join(dir, CompatRemote::DIR, "#{name}.json")))

  # Today's Remote, through every recorded call, on +dir+'s answers (as +version+ recorded them).
  def expect_remote_read(dir, version)
    transport = RemoteCorpusTransport.new(dir)
    results = begin
      CompatRemote.drive(CompatRemote.remote(transport), transport)
    rescue StandardError
      # An unrecorded request's 404 raises in Remote (RemoteTooOld): name the request instead.
      raise if transport.misses.empty?

      RSpec::Expectations.fail_with("today's Remote asked what #{version} has no answer for: #{transport.misses.inspect}")
    end
    expect(transport.misses).to eq([]), "today's Remote asked what #{version} has no answer for"
    expect(recorded(dir, "info").dig("reply", "version")).to eq(version)

    # Each feature today's Remote requires was in the recorded answer (require_feature! raised otherwise).
    required = CompatRemote::REQUIRED_FEATURES.map { |name| Samagotchi::SessionAccess::Remote.const_get(name) }
    expect(recorded(dir, "info").dig("reply", "features")).to include(*required)
    expect(results["resolve"]).to eq(CompatRemote::ID)
    expect(results["resolve_ambiguous"]).to be_a(Samagotchi::Session::AmbiguousId)
    expect(results["resolve_ambiguous"].ids).to contain_exactly(CompatRemote::ID, CompatRemote::OLD_ID, CompatRemote::HEAD_ID,
                                                                CompatRemote::BUSY_ID, CompatRemote::TASKS_ID)
    expect(results["resolve_head"]).to have_attributes(id: CompatRemote::HEAD_ID, asked: CompatRemote::OLD_ID, via: :head)
    expect_session_reads(results)
    expect_wait_reads(results)
    expect_refusal_reads(results)
  end

  def expect_session_reads(results)
    expect(results["show"]).to have_attributes(id: CompatRemote::ID, status: "idle", model_name: CompatRemote::MODEL,
                                               working_directory: CompatWire::CWD, display_title: CompatWire::PROMPT)
    expect(results["show"].owner).to be_worker
    expect(results["show_missing"]).to be_a(Samagotchi::Session::NotFound)
    expect(results["show_missing"].given).to eq(CompatRemote::MISSING_ID)

    rows = results["summaries"].to_h { |row| [row.id, row] }
    expect(rows.keys).to contain_exactly(CompatRemote::ID, CompatRemote::HEAD_ID, CompatRemote::BUSY_ID, CompatRemote::TASKS_ID)
    expect(rows[CompatRemote::ID]).to have_attributes(status: "idle", live: true, busy: false, cwd: CompatWire::CWD)
    expect(rows[CompatRemote::BUSY_ID]).to have_attributes(status: "running", live: true, busy: true)
    expect(rows[CompatRemote::HEAD_ID]).to have_attributes(continues: CompatRemote::OLD_ID, live: false)

    plan = results["delete_plan"]
    expect(plan).to have_attributes(session_id: CompatRemote::ID, chained: false, chain: nil)
    expect(plan.link).to have_attributes(workers: 1, turns: 0, links: 1, delete: [], leave: [], refusal: nil)
    expect(plan.link.tasks).to be_empty

    expect(results["peers"]).to match([have_attributes(name: CompatRemote::PEER, address: CompatRemote::PEER_ADDRESS, from: "compat")])
  end

  def expect_wait_reads(results)
    start = results["wait_prepare"]
    expect(start).to have_attributes(cursor: end_with("-#{CompatRemote::ENQUEUED_ID}.txt"), known_turn: true, running: false,
                                     live: true, settled: true, last_turn_id: CompatRemote::ENQUEUED_ID)
    expect(start.baseline).to have_attributes(messages: 2, question_id: nil, last_turn: CompatWire::STAMP)
    expect(results["wait"]).to have_attributes(status: :done, text: CompatWire::ANSWER, file: start.cursor)
  end

  def expect_refusal_reads(results)
    expect(results["busy"]).to have_attributes(error: "busy", session_id: CompatRemote::BUSY_ID, question: nil)
    refusal = results["tasks_running"]
    expect(refusal).to have_attributes(session_id: CompatRemote::TASKS_ID, reason: :tasks_running, worker_stopped: false)
    expect(refusal.tasks.unreadable.map(&:id)).to eq([CompatRemote::TASK_ID])
  end

  # Today's chi web, on the fixed state, answering each request +dir+
  # recorded: the same status, and every key path of the old reply still
  # there with the same JSON type (an old null takes any).
  def expect_today_answers(dir)
    CompatRemote.serve do |transport, roots|
      CompatRemote::CALLS.each do |name|
        old = recorded(dir, name)
        reply = transport.call(old["method"].downcase.to_sym, old["path"], query: old["query"], body: old["request"])
        expect(reply.status).to eq(old["status"]), "#{name}: today's chi web answered #{reply.status}: #{reply.body[0, 300]}"
        today = CompatWire.normalise(reply.json, version: Samagotchi::VERSION, roots: roots)
        lost = shape_differences(old["reply"], today)
        expect(lost).to be_empty, "#{name}: today's answer lost what an older chi --remote reads: #{lost.join("; ")}"
      end
    end
  end

  # Where +today+ lacks a key path +old+ has, or holds another JSON type
  # there. Array items are matched by their "id" when every one has one
  # (summaries' rows, ambiguous ids aside), else by place.
  def shape_differences(old, today, path = "$")
    return [] if old.nil?
    return ["#{path}: #{json_type(old)} became #{json_type(today)}"] unless json_type(old) == json_type(today)

    case old
    when Hash then old.flat_map { |key, value| today.key?(key) ? shape_differences(value, today[key], "#{path}.#{key}") : ["#{path}.#{key}: gone"] }
    when Array
      by_id = (old + today).all? { |item| item.is_a?(Hash) && item.key?("id") }
      old.each_with_index.flat_map do |item, index|
        match = by_id ? today.find { |row| row["id"] == item["id"] } : today[index]
        label = by_id ? "#{path}[id=#{item["id"]}]" : "#{path}[#{index}]"
        match.nil? && !item.nil? ? ["#{label}: gone"] : shape_differences(item, match, label)
      end
    else []
    end
  end

  def json_type(value)
    case value
    when Hash then "object"
    when Array then "array"
    when String then "string"
    when Numeric then "number"
    when true, false then "boolean"
    else "null"
    end
  end

  it "reads the newest previous release's remote samples with today's chi --remote" do
    wire, version = previous_wire
    expect_remote_read(wire, version)
  end

  it "answers the newest previous release's chi --remote requests with today's chi web" do
    wire, = previous_wire
    expect_today_answers(wire)
  end

  it "reads, and answers, the remote samples the recorder records now (the next release's)" do
    Dir.mktmpdir("chi-compat-remote-now-") do |dir|
      CompatRemote.record!(dir, version: Samagotchi::VERSION)
      expect_remote_read(dir, Samagotchi::VERSION)
      expect_today_answers(dir)
    end
  end
end
