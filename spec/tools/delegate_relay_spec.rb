# frozen_string_literal: true

require "timeout"
require "tmpdir"
require "json"
require "spec_helper"
require "samagotchi/worker_link"
require "samagotchi/tools/delegate_wait"
require "samagotchi/relay_desk"
require "samagotchi/owner_lock"
require "samagotchi/session_manager"

# DelegateWait with a relay: a child's approval goes to the parent's own
# question flow, the child is told through its Bridge (a fake here), and the
# parent's model sees only the outcome line.
RSpec.describe Samagotchi::Tools::DelegateWait, "approval relay" do
  let(:tmpdir) { Dir.mktmpdir("delegate-relay") }
  let(:locks) { [] }
  let(:parent) { make }
  let(:child) { make(parent_id: parent.id, prompt: "push the fix", status: "running", owner: true) }
  let(:cancelled) { [false] }
  let(:relay) { FakeRelay.new }
  let(:peers) do
    Samagotchi::Tools::Peers.new(session_id: parent.id, cwd: "/w", state_dir: tmpdir, cancelled: -> { cancelled[0] }, relay: relay)
  end
  let(:client) { FakeChild.new }
  let(:approval) do
    { id: "q1", kind: "approval", status: "pending", question: "execute: git push\n  why: publishes (rule git-push)",
      options: ["Allow once", "Allow this call for the session", "Deny"], multi_select: false, allow_freeform: true,
      approval: { tool: "execute", command: "git push", rule: "git-push", scopes: %w[once session] } }
  end

  # The parent's question flow: hands each card to the test's block, which
  # plays the user (an answer hash) or the watch (calls it until it closes).
  class FakeRelay
    attr_reader :cards, :relay_desk
    # foreign: the answer keeps its own id (another question's).
    attr_accessor :answer, :foreign

    # The limit of the parent's turn (RelayPeer#unanswered_minutes).
    def unanswered_minutes = nil

    def initialize
      @cards = []
      @relay_desk = Samagotchi::RelayDesk.new
    end

    def open_question(fields, watch:)
      @cards << fields
      # As the desk's: an answer carries its question's id.
      given = answer.call(fields, watch)
      given.is_a?(Samagotchi::QuestionAnswer) && !foreign ? given.with(id: fields[:id]) : given
    end
  end

  # The child's Bridge as BridgeClient sees it: records each relay POST and
  # answers with the status the test sets (and runs its on_answered).
  class FakeChild
    Response = Samagotchi::BridgeClient::Response
    attr_reader :posts
    attr_accessor :status, :on_answered, :error

    def initialize
      @posts = []
      @status = 200
    end

    def relay(action:, relay_id:, question_id:, **extra)
      @posts << { action: action, relay_id: relay_id, question_id: question_id, **extra }
      on_answered&.call if action == "answered"
      Response.new(status: action == "answered" ? status : 200, body: status == 200 ? "{}" : JSON.generate(error: error || "x"))
    end
  end

  before do
    stub_const("Samagotchi::Tools::DelegateWait::POLL_INTERVAL", 0.05)
    allow(Samagotchi::WorkerLink).to receive(:client).and_return(client)
  end

  after do
    locks.each(&:release)
    FileUtils.rm_rf(tmpdir)
  end

  def make(prompt: "hello", parent_id: nil, status: nil, owner: false)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: "/w", parent_id: parent_id).tap do |s|
      s.last_prompt = prompt
      s.status = status if status
      s.save(state_dir: tmpdir)
      locks << Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(s.id, state_dir: tmpdir), kind: "worker") if owner
    end
  end

  def update(session, **fields)
    s = Samagotchi::Session.load(session.id, state_dir: tmpdir)
    fields.each { |name, value| s.public_send(:"#{name}=", value) }
    s.save(state_dir: tmpdir)
  end

  # The child takes the answer: its question goes, its turn ends with +reply+.
  # At once, inside the relay's POST (no thread racing the wait's timeout):
  # the wait sees the reply on its next look.
  def finish_child(reply = "pushed")
    update(child, pending_question: nil)
    Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: tmpdir), reply)
    update(child, status: "idle")
  end

  # timeout-ok: a hang guard: the relay's own timeout returns it
  def wait(timeout: 5) = Timeout.timeout(10) { described_class.call(child.id, peers: peers, timeout: timeout, owner_grace: 0.3) }

  def user_answers(label, index, freeform: nil)
    answer = Samagotchi::QuestionAnswer.new(id: "pq", selected: [label], freeform: freeform, selected_indices: [index])
    relay.answer = ->(_fields, _watch) { answer }
  end

  it "keeps waiting on the follow-up's turn (DelegateCursor#turn) through the relay, and clears it at the end" do
    described_class.mark_turn(parent.id, child.id, "x1", state_dir: tmpdir)
    turns = []
    allow(Samagotchi::ReplyWait).to receive(:call).and_wrap_original do |original, *args, **options|
      turns << options[:turn]
      original.call(*args, **options)
    end
    update(child, pending_question: approval, interrupted_turn: { "enqueued_id" => "x1" })
    user_answers("Allow once", 0)
    client.on_answered = lambda do
      update(child, pending_question: nil)
      Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: tmpdir), "pushed", enqueued_id: "x1")
      update(child, status: "idle", interrupted_turn: nil)
    end

    expect(wait).to end_with("---\npushed")
    expect(turns).to eq(%w[x1 x1])
    expect(Samagotchi::Tools::DelegateCursors.get(parent.id, child.id, state_dir: tmpdir).turn).to be_nil
  end

  it "relays the approval to the parent's user and returns the child's reply with the outcome line" do
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    client.on_answered = -> { finish_child }

    expect(wait).to eq("session: #{child.id}\nstatus: answered\n" \
                       "approval relayed to your user: execute: git push → allowed once\n---\npushed")

    card = relay.cards.first
    expect(card).to include(kind: "approval", header: "Approve delegate #{child.id[0, 8]}'s tool call?")
    expect(card[:relay]).to include(child_id: child.id, child_question_id: "q1")
    expect(card[:question]).to start_with("delegate #{child.id[0, 8]} (\"push the fix\") asks:\n  execute: git push")
    expect(client.posts.map { |p| p[:action] }).to eq(%w[opened answered])
    relay_id = client.posts.first[:relay_id]
    expect(relay.relay_desk.status(relay_id)).to include(state: "answered", by: "user",
                                                         answer: { selected_indices: [0], freeform: nil, dismissed: false })
  end

  it "passes on no answer to another question: the child's approval stays open there" do
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    relay.foreign = true

    expect(wait).to include("still open")
    expect(client.posts.map { |p| p[:action] }).to eq(%w[opened closed])
    expect(relay.relay_desk.status(client.posts.first[:relay_id])).to include(state: "closed", answer: nil)
  end

  it "says denied with the user's reason, and a dismiss as dismissed (denied)" do
    update(child, pending_question: approval)
    user_answers("Deny", 2, freeform: "not on main")
    client.on_answered = -> { finish_child("ok, not pushing") }
    expect(wait).to include("approval relayed to your user: execute: git push → denied (\"not on main\")\n---\nok, not pushing")

    # A second approval in a later turn (the first reply was given).
    update(child, pending_question: approval.merge(id: "q2"), status: "running")
    relay.answer = ->(_fields, _watch) { { error: "no answer", id: "pq" } }
    client.on_answered = -> { finish_child("dropped it") }
    expect(wait).to include("→ dismissed (denied)\n---\ndropped it")
    expect(relay.relay_desk.status(client.posts.last[:relay_id])).to include(answer: { selected_indices: [], freeform: nil, dismissed: true })
  end

  it "records a parent agent's answer as one, so the child holds it to its own setting" do
    update(child, pending_question: approval)
    answer = Samagotchi::QuestionAnswer.new(id: "pq", selected: ["Allow once"], selected_indices: [0], by: "parent_agent")
    relay.answer = ->(_f, _w) { answer }
    client.status = 403
    client.on_answered = -> { finish_child }
    expect(wait).to include("→ refused by the child (a parent agent may not allow it); it waits for the user there")
    expect(relay.relay_desk.status(client.posts.last[:relay_id])).to include(by: "parent_agent")
  end

  # A child on a newer chi than this (older) worker: its Bridge asks for a secret.
  it "says the child's Bridge wanted its secret, not that the child refused the pick" do
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    client.status = 403
    client.error = Samagotchi::BridgeSecret::ERROR
    client.on_answered = -> { finish_child }
    outcome = wait
    expect(outcome).to include("→ not delivered (#{Samagotchi::BridgeSecret.refused(child.id)})")
    expect(outcome).not_to include("refused by the child")
  end

  it "closes the card when the child is answered first, and says so" do
    update(child, pending_question: approval)
    relay.answer = lambda do |_fields, watch|
      expect(watch.call).to be_nil
      finish_child("answered there")
      { error: "cancelled", reason: watch.call, id: "pq" }
    end
    expect(wait).to eq("session: #{child.id}\nstatus: answered\n" \
                       "approval relayed to your user: execute: git push → closed on the child\n---\nanswered there")
    # The watch asks the child how its question ended.
    expect(client.posts.map { |p| p.slice(:action, :reason) }).to eq([{ action: "opened" }, { action: "closed", reason: "answered_on_child" }])
  end

  # What a child says of its question once the card closed unanswered: one on
  # an older chi says only that it isn't pending (409).
  it "reads how a card nobody answered ended from the child's answer alone, never guessing that the call wasn't run" do
    response = ->(status, **body) { Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body)) }
    ended = lambda do |answer, **opts|
      allow(client).to receive(:relay).and_return(answer)
      Samagotchi::Tools::DelegateRelay.closed("unanswered", "it", client: client, relay_id: "r", qid: "q1", **opts).line
    end
    leave_it = ". Do not run it yourself or delegate it again in this turn: go on with the work that does not need it, and end your reply " \
               "with what waits for the user"
    expect(ended.call(response.call(200))).to eq("it → nobody answered here; it still waits for the user on the child#{leave_it}")
    expect(ended.call(response.call(409, unanswered: true))).to eq("it → nobody answered in time; the call was not run#{leave_it}")
    expect(ended.call(response.call(409))).to eq("it → closed on the child")
    expect(ended.call(response.call(500, error: "bridge_error")))
      .to eq("it → nobody answered here; the child could not be asked (bridge_error)#{leave_it}")
    allow(client).to receive(:relay).and_raise(Errno::ECONNREFUSED)
    expect(Samagotchi::Tools::DelegateRelay.closed("unanswered", "it", client: client, relay_id: "r", qid: "q1").line)
      .to eq("it → not delivered (the child's worker is gone)")
  end

  it "tells the model once per result not to run what nobody answered itself" do
    relay_module = Samagotchi::Tools::DelegateRelay
    lines = [relay_module::NOT_RUN, relay_module::NOT_SHOWN, relay_module::CLOSED_ON_CHILD].map { |outcome| relay_module.line("it", outcome) }
    text = described_class.with_outcomes("session: s\nstatus: answered\n---\nok", lines)
    expect(text).to eq("session: s\nstatus: answered\nit → nobody answered in time; the call was not run\n#{lines[1]}\n#{lines[2]}\n---\nok")
    expect(text.scan("Do not run it yourself").size).to eq(1)
  end

  it "says closed on the child when the child took another answer before the parent's (409)" do
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    client.status = 409
    client.on_answered = -> { finish_child }
    expect(wait).to include("→ closed on the child\n---\npushed")
  end

  it "closes the card when the child's worker is gone, and reports the worker gone" do
    update(child, pending_question: approval)
    relay.answer = lambda do |_fields, watch|
      locks.each(&:release)
      { error: "cancelled", reason: watch.call, id: "pq" }
    end
    expect(wait).to eq("session: #{child.id}\nstatus: worker_gone\n" \
                       "approval relayed to your user: execute: git push → not delivered (the child's worker is gone)\n" \
                       "the child's worker is gone (it stopped or crashed); delegate with session: #{child.id} starts it again with a message")
  end

  it "on a Stop leaves the child's question open, tells the child, and returns wait canceled" do
    update(child, pending_question: approval)
    relay.answer = ->(_f, _w) { { error: "cancelled", reason: "user", id: "pq" } }
    expect(wait).to eq("session: #{child.id}\nstatus: running\n" \
                       "approval relayed to your user: execute: git push → still open (your turn was stopped)\n" \
                       "wait canceled; the child keeps running; chi brings its reply as a delegate report")
    expect(client.posts.last).to include(action: "closed", reason: "stopped")
    expect(Samagotchi::Session.load(child.id, state_dir: tmpdir).pending_question.id).to eq("q1")
  end

  it "keeps the relayed outcome line when a message from the user ends the wait after the approval (the child keeps running)" do
    message = [false]
    peers.define_singleton_method(:input_waiting?) { message[0] }
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    client.on_answered = lambda do
      update(child, pending_question: nil)
      message[0] = true
    end

    expect(wait).to eq("session: #{child.id}\nstatus: running\n" \
                       "approval relayed to your user: execute: git push → allowed once\n" \
                       "no reply yet: a message from the user is waiting; the child keeps running. Read the message first. " \
                       "chi brings its reply as a delegate report; delegate_result #{child.id} waits again only if this turn needs it.")
  end

  it "doesn't end a wait on a message while the child's approval is still to relay: the user's card comes first" do
    peers.define_singleton_method(:input_waiting?) { true }
    update(child, pending_question: approval)
    user_answers("Allow once", 0)
    client.on_answered = -> { finish_child }

    expect(wait).to include("approval relayed to your user: execute: git push → allowed once\n---\npushed")
  end

  it "closes the relay on the desk when the relay fails before it settles, so none stays open" do
    update(child, pending_question: approval)
    relay.answer = ->(_f, _w) { raise IOError, "question flow broke" }
    expect { wait }.to raise_error(IOError)
    relay_id = client.posts.first[:relay_id]
    expect(relay.relay_desk.status(relay_id)).to include(state: "closed")
  end

  it "waits on after the relay for a turn that ends with no reply, not until the timeout" do
    update(child, pending_question: approval)
    user_answers("Deny", 2)
    client.on_answered = -> { update(child, pending_question: nil) }
    # The child's turn ends once the wait looks again after the relay (its
    # second ReplyWait leg), not on a thread racing it.
    legs = 0
    allow(Samagotchi::ReplyWait).to receive(:call).and_wrap_original do |original, *args, **opts|
      legs += 1
      update(child, status: "idle", last_turn: { "outcome" => "completed", "ended_at" => Time.now.iso8601(6) }) if legs == 2
      original.call(*args, **opts)
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect(wait(timeout: 30)).to include("status: no_answer\napproval relayed to your user: execute: git push → denied\n")
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(5, below: 30)
  end

  it "ends the wait for a turn that ended with no reply while the answer was being posted" do
    update(child, pending_question: approval)
    user_answers("Deny", 2)
    # The child takes the answer and ends its turn inside the relay's POST,
    # before the wait looks again.
    client.on_answered = lambda do
      update(child, pending_question: nil, status: "idle",
                    last_turn: { "outcome" => "completed", "ended_at" => Time.now.iso8601(6) })
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    expect(wait(timeout: 3)).to include("status: no_answer\napproval relayed to your user: execute: git push → denied\n")
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < time_bound(2, below: 3)
  end

  it "doesn't count the time the card was open against the timeout" do
    update(child, pending_question: approval)
    relay.answer = lambda do |_f, _w|
      # The card is open longer than the whole timeout (the time passing is
      # the point, not a wait for something); the child replies at once.
      sleep(1.3) # sleep-ok: the card's open time is the behaviour
      Samagotchi::QuestionAnswer.new(id: "pq", selected: ["Allow once"], selected_indices: [0])
    end
    client.on_answered = -> { finish_child }
    expect(wait(timeout: 1)).to include("status: answered\napproval relayed to your user: execute: git push → allowed once\n---\npushed")
  end

  it "pauses the timeout during the relay, never starts it over" do
    # The child asks 0.4 s into the wait and the card is open 0.5 s; the
    # child never replies. Each leg of the wait is a ReplyWait: the second
    # one gets what the first left of the timeout, the card's time not taken
    # off. The legs are timed around ReplyWait, not raced against a thread.
    legs = []
    clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    allow(Samagotchi::ReplyWait).to receive(:call).and_wrap_original do |original, *args, **opts|
      started = clock.call
      if legs.empty?
        sleep(0.4) # sleep-ok: the child asks 0.4 s into the wait, timed by the legs
        update(child, pending_question: approval)
      end
      original.call(*args, **opts).tap { legs << { timeout: opts[:timeout], took: clock.call - started } }
    end
    relay.answer = lambda do |_f, _w|
      sleep(0.5) # sleep-ok: the card's open time, which the timeout must not count
      Samagotchi::QuestionAnswer.new(id: "pq", selected: ["Allow once"], selected_indices: [0])
    end
    client.on_answered = -> { update(child, pending_question: nil) }

    expect(wait(timeout: 1)).to include("status: running\napproval relayed to your user: execute: git push → allowed once\nno reply yet after 1 s")
    expect(legs.size).to eq(2)
    first, second = legs
    left = 1 - first[:took]
    # At most what the first leg left (never started over), and not short
    # by the 0.5 s the card was open (paused): only the few ms around the
    # ReplyWait calls are counted besides.
    expect(second[:timeout]).to be <= [left, 0].max
    expect(second[:timeout]).to be > left - 0.25 if left > 0
    expect(first[:timeout]).to eq(1)
  end

  describe "other running children's approvals while the parent waits (D2)" do
    let(:other) { make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true) }

    before { stub_const("Samagotchi::Tools::DelegateRelay::OTHERS_EVERY", 0.05) }

    it "relays them too, and gives each outcome in that child's own next result" do
      update(other, pending_question: approval.merge(id: "o1", approval: approval[:approval].merge(command: "rm -rf tmp")))
      user_answers("Allow once", 0)
      client.on_answered = lambda do
        next unless client.posts.last[:question_id] == "o1"

        update(other, pending_question: nil)
        Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(child.id, state_dir: tmpdir), "child done")
        update(child, status: "idle")
      end

      expect(wait).to eq("session: #{child.id}\nstatus: answered\n---\nchild done")
      expect(relay.cards.map { |c| c[:relay][:child_id] }).to eq([other.id])

      Samagotchi::SessionInbox.write_output(Samagotchi::Session.session_dir(other.id, state_dir: tmpdir), "linted")
      update(other, status: "idle")
      expect(described_class.call(other.id, peers: peers, timeout: 5)).to eq(
        "session: #{other.id}\nstatus: answered\napproval relayed to your user: execute: rm -rf tmp → allowed once\n---\nlinted"
      )
    end

    it "says on the card how many more delegates wait, one card at a time" do
      update(other, pending_question: approval.merge(id: "o1", created_at: "2026-01-01T00:00:01Z"))
      update(child, pending_question: approval.merge(created_at: "2026-01-01T00:00:02Z"))
      user_answers("Deny", 2)
      client.on_answered = lambda do
        posted = client.posts.last[:question_id]
        if posted == "q1"
          finish_child
        else
          update(other, pending_question: nil)
        end
      end

      expect(wait).to include("approval relayed to your user: execute: git push → denied\n---\npushed")
      expect(relay.cards.first[:header]).to end_with("(+1 more delegate waiting)")
      expect(relay.cards.first[:relay][:child_id]).to eq(child.id)
    end
  end

  # The cost of the look at the other children: the listing of every
  # session is made once per RE_LIST_AFTER (the first look's), and the
  # looks between read the children's own session files — so a question
  # that appears between two looks is relayed at the next look, and a
  # child made during the wait is seen at the next re-listing.
  describe "the other children's listing (cost)" do
    let(:outcomes) { [] }
    let(:others) do
      Samagotchi::Tools::DelegateRelay::Others.new(parent_id: parent.id, except: child.id, relay: relay,
                                                   state_dir: tmpdir,
                                                   on_outcome: ->(id, outcome) { outcomes << [id, outcome] }, every: 0)
    end

    before do
      @listings = 0
      allow(Samagotchi::SessionManager).to receive(:fleet).and_wrap_original do |original, **opts|
        @listings += 1
        original.call(**opts)
      end
    end

    it "polls and counts without re-listing until RE_LIST_AFTER has passed" do
      make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true)
      5.times { others.poll }
      expect(@listings).to eq(1)

      expect(others.count).to eq(0)
      expect(@listings).to eq(1)
    end

    it "relays at the next poll a question that appeared between polls" do
      other = make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true)
      others.poll
      expect(outcomes).to be_empty

      update(other, pending_question: approval.merge(id: "o1"))
      user_answers("Deny", 2)
      client.on_answered = -> { update(other, pending_question: nil) }
      others.poll

      expect(outcomes.map(&:first)).to eq([other.id])
      expect(outcomes.first.last.line).to end_with("→ denied")
      expect(relay.cards.size).to eq(1)
      expect(@listings).to eq(1) # the look read the child's own file
    end

    it "reads a child's session without its messages" do
      other = make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true)
      # Messages on the child: a read that took them would parse them here.
      s = Samagotchi::Session.load(other.id, state_dir: tmpdir)
      s.messages = [{ role: "user", content: "lint it" }, { role: "model", content: "done" }]
      s.save(state_dir: tmpdir)
      calls = []
      allow(Samagotchi::Session).to receive(:load).and_wrap_original do |original, *args, **opts|
        calls << opts
        original.call(*args, **opts)
      end

      others.poll

      expect(calls).not_to be_empty
      expect(calls.map { |opts| opts[:messages] }).to all(be(false))
    end

    it "sees a child made during the wait at the next re-listing" do
      stub_const("Samagotchi::Tools::DelegateRelay::Others::RE_LIST_AFTER", -1.0)
      others.poll
      expect(outcomes).to be_empty

      later = make(parent_id: parent.id, prompt: "btw keep", status: "running", owner: true)
      update(later, pending_question: approval.merge(id: "n1"))
      user_answers("Deny", 2)
      others.poll

      expect(@listings).to eq(2)
      expect(relay.cards.map { |c| c[:relay][:child_id] }).to eq([later.id])
      expect(outcomes.map(&:first)).to eq([later.id])
    end
  end

  # P4: a hook's question the parent can't usefully answer under the
  # child's strategy goes to the parent's user; one it can comes back to the
  # model as before.
  describe "a hook's question (P4)" do
    let(:cost_cap) do
      { id: "h1", kind: "hook", hook: "cost-cap", status: "pending", header: "Cost cap",
        question: "This session spent $5.00 of its $5.00 cap.", options: %w[Continue Stop], effects: %w[spend deny],
        multi_select: false, allow_freeform: false }
    end

    it "relays it under the child's own hard, the outcome line naming the pick" do
      update(child, pending_question: cost_cap, parent_answers: "hard")
      user_answers("Stop", 1)
      client.on_answered = -> { finish_child("stopped at the cap") }

      expect(wait).to eq("session: #{child.id}\nstatus: answered\n" \
                         "hook question relayed to your user: Cost cap → Stop\n---\nstopped at the cap")
      card = relay.cards.first
      expect(card).to include(kind: "hook", header: "delegate #{child.id[0, 8]} asks: Cost cap", effects: %w[spend deny])
      expect(card).not_to have_key(:approval)
    end

    it "says dismissed (not denied: the hook decides) and refused by the child" do
      update(child, pending_question: cost_cap, parent_answers: "hard")
      relay.answer = ->(_fields, _watch) { { error: "no answer", id: "pq" } }
      client.on_answered = -> { finish_child("dropped") }
      expect(wait).to include("hook question relayed to your user: Cost cap → dismissed\n---\ndropped")

      update(child, pending_question: cost_cap.merge(id: "h2"), status: "running")
      answer = Samagotchi::QuestionAnswer.new(id: "pq", selected: ["Continue"], selected_indices: [0], by: "parent_agent")
      relay.answer = ->(_f, _w) { answer }
      client.status = 403
      client.on_answered = -> { finish_child("still capped") }
      expect(wait).to include("Cost cap → refused by the child (a parent agent may not pick it); it waits for the user there")
    end

    it "gives it back to the model under soft, as before" do
      update(child, pending_question: cost_cap)
      expect(wait).to include("status: question\nChild #{child.id} is waiting for an answer (hook): Cost cap")
      expect(relay.cards).to be_empty
    end

    it "doesn't relay again a hook question already answered on a relay (a refused one waits on the child)" do
      update(child, pending_question: cost_cap, parent_answers: "hard")
      id = relay.relay_desk.open(child_id: child.id, child_question_id: "h1")
      relay.relay_desk.record(id, selected_indices: [0], by: "parent_agent")
      expect(wait).to include("waiting for an answer (hook): Cost cap")
      expect(relay.cards).to be_empty
    end

    it "relays a refused approval again at the next wait, as before P4" do
      update(child, pending_question: approval)
      answer = Samagotchi::QuestionAnswer.new(id: "pq", selected: ["Allow once"], selected_indices: [0], by: "parent_agent")
      relay.answer = ->(_f, _w) { answer }
      client.status = 403
      expect(wait(timeout: 0.5)).to include("→ refused by the child (a parent agent may not allow it)")

      client.status = 200
      user_answers("Deny", 2)
      client.on_answered = -> { finish_child("not pushing") }
      expect(wait).to include("approval relayed to your user: execute: git push → denied\n---\nnot pushing")
      expect(relay.cards.size).to eq(2)
    end

    # M-c: the look at the other children asks the same rule: a cost cap the
    # parent may answer (soft) isn't relayed, a deny-only one (hard) is.
    it "relays another child's hook question only when the parent may only deny it" do
      stub_const("Samagotchi::Tools::DelegateRelay::OTHERS_EVERY", 0.05)
      soft_child = make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true)
      hard_child = make(parent_id: parent.id, prompt: "fmt it", status: "running", owner: true)
      update(soft_child, pending_question: cost_cap.merge(id: "s1", created_at: "2026-01-01T00:00:01Z"))
      update(hard_child, pending_question: cost_cap.merge(id: "x1", created_at: "2026-01-01T00:00:02Z"),
                         parent_answers: "hard")
      user_answers("Stop", 1)
      client.on_answered = lambda do
        update(hard_child, pending_question: nil)
        finish_child("child done")
      end
      expect(wait).to eq("session: #{child.id}\nstatus: answered\n---\nchild done")
      expect(relay.cards.map { |c| c[:relay][:child_question_id] }).to eq(["x1"])
    end

    it "relays another running child's hook question while the parent waits on this one" do
      stub_const("Samagotchi::Tools::DelegateRelay::OTHERS_EVERY", 0.05)
      other = make(parent_id: parent.id, prompt: "lint it", status: "running", owner: true)
      update(other, pending_question: cost_cap.merge(id: "o1"), parent_answers: "hard")
      user_answers("Stop", 1)
      client.on_answered = lambda do
        update(other, pending_question: nil)
        finish_child("child done")
      end
      expect(wait).to eq("session: #{child.id}\nstatus: answered\n---\nchild done")
      expect(relay.cards.map { |c| [c[:kind], c[:relay][:child_id]] }).to eq([["hook", other.id]])
    end
  end

  it "keeps today's path for the model's own questions, and without a relay" do
    update(child, pending_question: { id: "q1", question: "Which one?", options: %w[A B] })
    expect(wait).to include("status: question\nChild #{child.id} is waiting for an answer (question): Which one?")

    # A new question (the one reported above moved the parent's cursor past it).
    update(child, pending_question: approval.merge(id: "q2"))
    plain = Samagotchi::Tools::Peers.new(session_id: parent.id, state_dir: tmpdir, cancelled: false)
    expect(described_class.call(child.id, peers: plain, timeout: 5)).to include("waiting for an answer (approval)")
    expect(relay.cards).to be_empty
  end
end

# P4: which of a delegate's questions the parent relays to its user: every
# approval, and a hook's question the parent can't usefully answer under the
# child's strategy (Guardrails::ParentPolicy.parent_decides?).
RSpec.describe Samagotchi::Tools::DelegateRelay, ".relayable?" do
  let(:relay) { Object.new }
  let(:cost_cap) do
    Samagotchi::PendingQuestion.new(id: "h1", kind: "hook", options: %w[Continue Stop], effects: %w[spend deny])
  end

  def strategy(name) = Samagotchi::Guardrails::ParentPolicy.strategy(name)

  it "relays a hook question only when the parent may pick nothing but a deny" do
    expect(described_class.relayable?(relay, cost_cap, strategy: strategy("hard"))).to be(true)
    expect(described_class.relayable?(relay, cost_cap, strategy: strategy("standard"))).to be(false)
    expect(described_class.relayable?(relay, cost_cap, strategy: strategy("soft"))).to be(false)
  end

  it "relays every approval, never the model's question or the step-limit continue, and nothing without a relay" do
    approval = Samagotchi::PendingQuestion.new(id: "a1", kind: "approval", options: ["Allow once", "Deny"])
    question = Samagotchi::PendingQuestion.new(id: "q1", options: %w[A B])
    continue = Samagotchi::PendingQuestion.new(id: "c1", kind: "continue", options: %w[Continue Stop])
    hard = strategy("hard")
    expect(described_class.relayable?(relay, approval, strategy: strategy("soft"))).to be(true)
    expect(described_class.relayable?(relay, question, strategy: hard)).to be(false)
    expect(described_class.relayable?(relay, continue, strategy: hard)).to be(false)
    expect(described_class.relayable?(nil, cost_cap, strategy: hard)).to be(false)
  end
end

RSpec.describe Samagotchi::Tools::DelegateRelay, ".label" do
  def question(**fields) = Samagotchi::PendingQuestion.new(id: "q1", **fields)

  it "names a hook question by the asking hook's header, else its hook" do
    expect(described_class.label(question(kind: "hook", header: "Cost cap", hook: "plugin.rb (bundle cost-cap)")))
      .to eq("hook question relayed to your user: Cost cap")
    expect(described_class.label(question(kind: "hook", hook: "plugin.rb (bundle cost-cap)")))
      .to eq("hook question relayed to your user: plugin.rb (bundle cost-cap)")
  end

  it "keeps the asking hook's header down a chain (a relayed card's own header is the relay's)" do
    relayed = question(kind: "hook", header: "delegate ab12 asks: Cost cap", hook: "h.rb",
                       relay: { "header" => "Cost cap", "chain" => ["ab12"] })
    expect(described_class.label(relayed)).to eq("hook question relayed to your user: Cost cap")
    expect(described_class.line(described_class.label(relayed), "Stop")).to eq("hook question relayed to your user: Cost cap → Stop")
  end

  it "names an approval by its call, from a saved session's string keys too" do
    approval = question(kind: "approval", approval: { "tool" => "execute", "command" => "git push" })
    expect(described_class.label(approval)).to eq("approval relayed to your user: execute: git push")
  end
end
