# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "fileutils"

require "samagotchi/web/away"
require "samagotchi/session"
require "support/session_hubs"

# When the owner is back at a chi page, and the one list all their devices
# share (Web::Away), on a clock the examples move. The sessions are real
# files behind a real hub; which one goes where is rows_spec's.
RSpec.describe Samagotchi::Web::Away do
  around do |example|
    Dir.mktmpdir("away") do |tmp|
      @tmp = File.realpath(tmp)
      example.run
    ensure
      stop_session_hubs
    end
  end

  let(:state_dir) { File.join(@tmp, "samagotchi", "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:file) { File.join(@tmp, "samagotchi", "web_away.json") }
  # Long past: a session saved here (its updated_at is the real clock's) changed after it.
  let(:noon) { Time.utc(2020, 12, 22, 12, 0, 0) }
  # Minutes since noon: the clock, and when a prompt was last typed at a chi prompt.
  let(:clock) { { at: 0, prompt: nil } }
  let(:live) { [] }
  let(:manager) do
    alive = live
    Class.new do
      define_method(:session_owner) { |id, **| alive.include?(id) ? Samagotchi::OwnerLock::Owner.new(kind: "worker", pid: 1) : nil }
      def retention_sweep_if_due(**) = nil
    end.new
  end
  let(:hub) { make_hub }
  let(:away) do
    described_class.new(hub: hub, state_dir: state_dir, clock: -> { time(clock[:at]) },
                        prompted: -> { clock[:prompt] && time(clock[:prompt]) })
  end
  # Every info line: none may carry a name.
  let(:logged) { [] }
  # The session the owner is in at noon, idle since the morning.
  let!(:desk) { session("desk", ended: -60, wrote: -70) }

  before do
    allow(Samagotchi::Log).to receive(:info) { |_tag, event, **fields| logged << [event, fields] }
  end

  # The away_* lines only: background threads log their own in between.
  def away_logged = logged.select { |event, _| event.start_with?("away_") }

  def make_hub
    Samagotchi::Web::SessionHub.new(state_dir: state_dir, manager: manager, installed_versions: Struct.new(:newest).new(nil))
  end

  def time(minutes) = noon + (minutes * 60)
  def iso(minutes) = time(minutes).iso8601(3)

  def session(title, ended: nil, outcome: "completed", wrote: nil, **fields)
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: @tmp, test_run: false).tap do |s|
      s.title = title
      fields.each { |key, value| s.public_send(:"#{key}=", value) }
      ends(s, ended, outcome) if ended
      write(s, wrote, "words for #{title}") if wrote
      s.save(state_dir: state_dir)
    end.id
  end

  def running(title) = session(title, status: "running").tap { |id| live << id }

  def ends(session, minutes, outcome = "completed")
    session.status = "idle"
    session.last_turn = Samagotchi::LastTurn.new(outcome: outcome, ended_at: iso(minutes), seconds: 60.0)
  end

  def write(session, minutes, text)
    session.messages += [{ role: "user", content: text, at: iso(minutes) }]
  end

  def change(id)
    loaded = Samagotchi::Session.load(id, state_dir: state_dir)
    yield loaded
    loaded.save(state_dir: state_dir)
    hub.scan(tick: false)
  end

  # A question open in a session a worker runs.
  def ask(id, minutes)
    live << id
    dir = Samagotchi::Session.session_dir(id, state_dir: state_dir)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "bridge.json"), JSON.generate(port: 4321, pid: 1))
    change(id) { |s| s.pending_question = { id: "q1", question: "Which?", kind: "question", created_at: iso(minutes) } }
    id
  end

  def archive(id) = change(id) { Samagotchi::ArchiveStore.archive(id, state_dir: state_dir) }

  def answer(id) = change(id) { |s| s.pending_question = nil }

  # A page's report at +minutes+: touched +ago+ minutes before (nil: never).
  def report(minutes, ago: nil, look: true, **fields)
    clock[:at] = minutes
    away.report({ "page" => "p", "front" => true, "look" => look, "touched_ms" => ago && (ago * 60_000),
                  **fields.transform_keys(&:to_s) })
  end

  def touch(minutes, **) = report(minutes, ago: 0, **)
  def look(minutes, **) = report(minutes, **)

  def rows(list) = list && list[:rows].map { |row| [row[:name], row[:group]] }
  def saved = JSON.parse(File.read(file))

  describe "away and back" do
    it "is nothing on a first run: no file, no list, and a look writes none" do
      session("done", ended: 1)
      expect(look(300)).to be_nil
      expect(File.exist?(file)).to be(false)
      expect(touch(301)).to be_nil
      expect(saved).to include("here" => iso(301), "session" => nil, "list" => nil)
    end

    it "takes a first touch some seconds old too" do
      report(5, ago: 0.2, session: desk)
      expect(saved).to include("here" => iso(4.8), "session" => desk)
    end

    it "is back after 45 minutes without a touch, not after 44" do
      touch(0, session: desk)
      session("done", ended: 10)
      expect(look(44)).to be_nil
      expect(rows(look(45))).to eq([%w[desk middle], %w[done finished]])
      expect(touch(46)).to include(since_s: 46 * 60, fixed: true)
    end

    it "is not back by a touch at 44 minutes either, which starts the time again" do
      touch(0, session: desk)
      session("done", ended: 10)
      expect(touch(44)).to be_nil
      expect(look(60)).to be_nil
      expect(look(44 + 45)).to be_nil # nothing ended since, and not 3 hours
    end

    it "fixes nothing by looking: a look on the phone, then on the laptop, then the touch that does" do
      touch(0, session: desk)
      before = File.read(file)
      first = session("first", ended: 10)
      expect(rows(look(50))).to eq([%w[desk middle], %w[first finished]])
      expect(File.read(file)).to eq(before)
      session("second", ended: 55)
      expect(look(60)).to include(fixed: false, since_s: 3600, opened: 0)
      expect(away_logged).to eq([])

      expect(rows(touch(61))).to eq([%w[desk middle], %w[second finished], %w[first finished]])
      session("late", ended: 62)
      hub.scan(tick: false)
      expect(rows(look(63))).to eq([%w[desk middle], %w[second finished], %w[first finished]])
      expect(saved["list"]).to include("since" => iso(0), "shown_at" => iso(61))
      expect(saved["list"]["rows"].last).to eq([first, "finished"])
      expect(away_logged).to eq([["away_shown", { away_s: 3660, need: 0, middle: 1, finished: 2, running: 0, joined: 0 }]])
    end

    it "gives no new list to a page that isn't looked at" do
      touch(0, session: desk)
      session("done", ended: 10)
      expect(look(60, look: false)).to be_nil
      expect(rows(look(60))).to include(%w[done finished])
    end

    it "comes with the last session alone after 3 hours, or with text left unsent there" do
      touch(0, session: desk, draft: false)
      expect(look(179)).to be_nil
      expect(look(180)[:rows]).to match([a_hash_including(id: desk, group: "middle", draft: false, state: "finished",
                                                          wrote: { text: "words for desk", age_s: 250 * 60 })])

      touch(180, session: desk, draft: true)
      away.close
      expect(look(180 + 44)).to be_nil
      expect(look(180 + 45)).to include(counts: { need: 0, finished: 0 }, rows: [a_hash_including(id: desk, draft: true)])
    end

    it "marks the unsent text on the row that needs the owner too, when it is that session" do
      touch(0, session: ask(desk, -5), draft: true)
      expect(look(60)[:rows]).to match([a_hash_including(id: desk, group: "need", draft: true, wrote: nil)])
    end

    it "has no list for sessions still running alone" do
      touch(0)
      running("run")
      expect(look(300)).to be_nil
    end
  end

  describe "which touch counts" do
    let!(:other) { session("other", ended: -90) }

    it "takes the touch's own time, so an old tab's late beacon after a newer touch changes nothing" do
      touch(0, session: desk)
      touch(10, session: other, draft: true)
      before = File.read(file)
      expect(report(12, ago: 8, look: false, session: desk, draft: false)).to be_nil
      expect(File.read(file)).to eq(before)

      session("done", ended: 20)
      expect(rows(look(56))).to eq([%w[other middle], %w[done finished]])
    end

    it "remembers a touch too close to the last one to be written, against an older tab's beacon" do
      touch(0, session: desk)
      touch(0.4, session: desk)
      report(0.5, ago: 0.3, look: false, session: other)
      expect(saved).to include("session" => desk, "here" => iso(0))
    end

    it "takes the session a page moved to since, reported with the same touch" do
      touch(0, session: desk)
      report(0.5, ago: 0.5, session: other)
      expect(saved["session"]).to eq(other)
    end

    it "keeps the session and its draft flag through the start page and an id the hub doesn't know" do
      touch(0, session: desk, draft: true)
      touch(1, session: nil, draft: false)
      touch(2, session: "nobody", draft: false)
      touch(3, session: 7)
      expect(saved).to include("session" => desk, "draft" => true, "here" => iso(3))
    end

    it "takes an old page's report in front as a touch now, one behind as none, and a bad touched_ms as none" do
      touch(0)
      clock[:at] = 20
      expect(away.report({ "page" => "p", "front" => false })).to be_nil
      ["soon", -5, true, [], 1e300, Float::NAN].each do |bad|
        away.report({ "page" => "p", "front" => true, "look" => true, "touched_ms" => bad })
      end
      expect(saved["here"]).to eq(iso(0))
      away.report({ "page" => "p", "front" => true })
      expect(saved["here"]).to eq(iso(20))
    end

    it "makes no list by an old page's touch, which shows none: it ends the break, and a list kept from before stays" do
      old_page = ->(minutes) { (clock[:at] = minutes) && away.report({ "page" => "p", "front" => true }) }
      touch(0, session: desk)
      session("done", ended: 10)
      old_page.call(60)
      expect(saved.values_at("here", "list")).to eq([iso(60), nil])
      expect(look(61)).to be_nil

      session("next", ended: 70)
      touch(120)
      session("later", ended: 130)
      old_page.call(200)
      expect(rows(look(201))).to eq([%w[desk middle], %w[next finished]])
    end

    it "counts a prompt typed at any chi prompt as being here, a future one as now" do
      touch(0, session: desk)
      session("done", ended: 10)
      clock[:prompt] = 30
      expect(look(74)).to be_nil
      expect(look(75)).to be_nil # back, but nothing ended since the prompt
      session("later", ended: 40)
      expect(look(75)).to include(since_s: 45 * 60, counts: { need: 0, finished: 1 })
      clock[:prompt] = 500
      expect(look(300)).to be_nil
    end

    it "reads a stored time in the future (the clock went back) as now" do
      touch(500, session: desk)
      expect(look(0)).to be_nil
      expect(saved["here"]).to eq(iso(0))
      session("done", ended: 10)
      expect(rows(look(45))).to include(%w[done finished])
    end

    it "writes for time alone at most every 30 s, and at once when the session or its draft changed" do
      inode = -> { File.stat(file).ino }
      touch(0, session: desk)
      first = inode.call
      touch(0.2, session: desk)
      touch(0.4, session: desk)
      expect(inode.call).to eq(first)
      touch(0.5, session: desk)
      expect(second = inode.call).not_to eq(first)
      touch(0.6, session: desk, draft: true)
      expect(inode.call).not_to eq(second)
    end

    it "follows the file when something else wrote it (another chi web, a restored one)" do
      touch(0, session: desk)
      touch(0.1, session: desk)
      session("done", ended: -30)
      File.write(file, JSON.generate(saved.merge("here" => iso(-50))))
      expect(rows(look(1))).to eq([%w[desk middle], %w[done finished]])
    end
  end

  describe "going through it" do
    let!(:done) { session("done", ended: 10) }
    let!(:asks) { ask(session("asks", ended: -200), 20) }

    before { touch(0, session: desk) }

    it "drops a finished row once opened, on every device, and keeps one that waits until it doesn't" do
      expect(rows(touch(60))).to eq([%w[asks need], %w[desk middle], %w[done finished]])
      clock[:at] = 61
      expect(rows(away.open(asks))).to eq([%w[asks need], %w[desk middle], %w[done finished]])
      expect(away.open(done)).to include(opened: 2, counts: { need: 1, finished: 0 })
      expect(rows(look(62))).to eq([%w[asks need], %w[desk middle]])

      answer(asks)
      expect(look(63)).to be_nil
      expect(saved["list"]).to be_nil
      expect(away_logged.last).to eq(["away_ended", { how: "seen", after_s: 180, opened: 2, left_need: 0, left_finished: 0 }])
    end

    it "is over with the last counted row opened, whatever still runs or the owner was in the middle of" do
      answer(asks)
      run = running("run")
      expect(rows(touch(60))).to eq([%w[desk middle], %w[done finished], %w[run running]])
      expect(rows(away.open(run))).to eq([%w[desk middle], %w[done finished]])
      expect(away.open(done)).to be_nil
      expect(away_logged.map(&:first)).to eq(%w[away_shown away_ended])
    end

    it "keeps the other rows after a send in the open session, counted once however often" do
      touch(60)
      expect(away.open(desk)).to include(opened: 1, counts: { need: 1, finished: 1 })
      expect(away.open(desk)).to include(opened: 1)
      expect(rows(look(61))).to eq([%w[asks need], %w[done finished]])
    end

    it "takes a first touch that is a tap on a card: the list is fixed, then the row goes" do
      clock[:at] = 60
      expect(away.open(done)).to include(fixed: true, opened: 1, since_s: 3600, counts: { need: 1, finished: 0 })
      expect(saved).to include("session" => done, "here" => iso(60))
      expect(away_logged).to eq([["away_shown", { away_s: 3600, need: 1, middle: 1, finished: 1, running: 0, joined: 0 }]])
    end

    it "takes a first touch that is a send: its own prompt in the history doesn't hide the break" do
      clock[:at] = 60
      away.touch
      clock[:prompt] = 60
      expect(away.open(desk)).to include(opened: 1, counts: { need: 1, finished: 1 })
    end

    it "counts a session a Continue opened, without a touch" do
      touch(60)
      clock[:at] = 70
      away.open(done, touch: false)
      expect(saved).to include("here" => iso(60), "session" => desk)
      expect(saved["list"]["opened"]).to eq([done])
    end

    it "ends for good on Close, also before the late report of the touch that made it" do
      expect(rows(look(60))).to include(%w[done finished])
      expect(away.close).to be_nil
      expect(away_logged.map(&:first)).to eq(%w[away_shown away_ended])
      expect(away_logged.last.last).to eq({ how: "closed", after_s: 0, opened: 0, left_need: 1, left_finished: 1 })
      expect(report(60.1, ago: 0.2)).to be_nil
      expect(look(70)).to be_nil
    end

    it "keeps the line for a question nobody answers, Close ends it, and the next break has it again" do
      touch(60)
      away.open(done)
      expect(rows(look(90))).to eq([%w[asks need], %w[desk middle]])
      away.close
      expect(look(91)).to be_nil
      expect(rows(look(140))).to eq([%w[asks need], %w[done middle]])
    end

    it "sees a reply from a terminal: that row goes, the others stay; an agent's line there is no reply" do
      other = session("other", ended: 15)
      touch(60)
      change(done) { |s| write(s, 65, "and the docs?") }
      expect(rows(look(66))).to include(%w[done finished]) # no prompt was typed anywhere: no session is read
      clock[:prompt] = 65
      expect(look(66)).to include(opened: 1)
      expect(rows(look(66))).to eq([%w[asks need], %w[desk middle], %w[other finished]])

      change(other) { |s| s.messages += [{ role: "user", content: "go on", client_id: "agent:claude", at: iso(66) }] }
      clock[:prompt] = 67
      expect(rows(look(68))).to include(%w[other finished])
    end

    it "with only the last session in it, is over at the first open" do
      answer(asks)
      change(done) { |s| ends(s, -10) }
      touch(1, session: desk, draft: true)
      expect(rows(touch(60, session: desk, draft: true))).to eq([%w[desk middle]])
      expect(rows(look(61))).to eq([%w[desk middle]])
      expect(away.open(done)).to be_nil
      expect(away_logged.last).to match(["away_ended", a_hash_including(how: "seen", opened: 1)])
    end
  end

  describe "what happens to a row meanwhile" do
    before { touch(0, session: desk) }

    it "lets a running row that ended stay and say so, not counted" do
      run = running("run")
      done = session("done", ended: 10)
      touch(60)
      change(run) { |s| ends(s, 70, "failed") }
      list = look(71)
      expect(list[:rows].last).to include(name: "run", group: "running", state: "failed", age_s: 60)
      expect(list[:counts]).to eq(need: 0, finished: 1)
      expect(away.open(done)).to be_nil
    end

    it "follows a session continued, and drops one archived or deleted" do
      ids = %w[one two three].map { |title| session(title, ended: 10) }
      touch(60)
      child = session("one again", continues: ids[0])
      ids.first(2).each { |id| Samagotchi::ArchiveStore.archive(id, state_dir: state_dir) }
      File.delete(Samagotchi::Session.session_file(ids[2], state_dir: state_dir))
      hub.scan(tick: false)
      expect(rows(look(61))).to contain_exactly(%w[desk middle], ["one again", "finished"])
      expect(away.open(child)).to be_nil
    end

    it "is over once its last row is gone, counted or not" do
      touch(0, session: desk)
      touch(200)
      expect(rows(touch(201))).to eq([%w[desk middle]])
      archive(desk)
      expect(touch(202)).to be_nil
      expect(saved["list"]).to be_nil
    end

    it "drops the newest link's row when an older link of the chain is opened" do
      touch(0, session: desk)
      old = session("old", ended: 10)
      session("next", ended: 20, continues: old)
      archive(old)
      session("other", ended: 5)
      touch(60)
      expect(rows(away.open(old))).to eq([%w[desk middle], %w[other finished]])
    end

    it "takes no row for a deleted session's when the hub knows one session but has read no file yet" do
      touch(0, session: desk)
      session("done", ended: 10)
      touch(60)
      fresh = described_class.new(hub: make_hub.tap { |hub| hub.touch(desk) }, state_dir: state_dir, clock: -> { time(61) }, prompted: -> {})
      expect(rows(fresh.report({ "look" => true, "touched_ms" => nil }))).to eq([%w[desk middle], %w[done finished]])
    end

    it "loses nothing when chi web starts again and its hub has read no session yet" do
      session("done", ended: 10)
      touch(60)
      again = described_class.new(hub: make_hub, state_dir: state_dir, clock: -> { time(61) }, prompted: -> {})
      expect(rows(again.report({ "look" => true, "touched_ms" => nil }))).to eq([%w[desk middle], %w[done finished]])
    end
  end

  it "makes a new list after a second break: only finished rows never opened come along, with their own ages" do
    touch(0, session: desk)
    one = session("one", ended: 10)
    session("two", ended: 12)
    run = running("run")
    asks = ask(session("asks", ended: -100), 20)
    touch(60)
    away.open(one)
    answer(asks)
    change(run) { |s| ends(s, 65) }
    session("three", ended: 80)

    list = touch(120)
    expect(list).to include(since_s: 3600, opened: 0, counts: { need: 0, finished: 3 })
    expect(rows(list)).to eq([%w[one middle], %w[three finished], %w[run finished], %w[two finished]])
    expect(list[:rows].last[:age_s]).to eq(108 * 60)
    expect(away_logged.map(&:first)).to eq(%w[away_shown away_shown])
    expect(away_logged.last.last).to include(away_s: 3600, finished: 3, joined: 1)
  end

  it "logs a short break (20 to 45 minutes) with how much finished in it, once" do
    touch(0, session: desk)
    session("done", ended: 10)
    touch(19)
    touch(40)
    session("more", ended: 50)
    hub.scan(tick: false)
    look(60)
    touch(70)
    expect(away_logged).to eq([["away_short", { away_s: 21 * 60, finished: 0 }], ["away_short", { away_s: 30 * 60, finished: 1 }]])
  end

  it "keeps no name and no text in the file or the log, and says none in a failure" do
    touch(0, session: desk)
    session("Secret plan", ended: 10, wrote: 5)
    touch(60)
    expect(File.read(file)).not_to match(/Secret|words/)
    away.close
    expect(logged.inspect).not_to match(/Secret|words/)
    allow(Samagotchi::Log).to receive(:warn)
    allow(hub).to receive(:entries).and_raise(ArgumentError, "Secret")
    expect(look(200)).to be_nil
    expect(Samagotchi::Log).to have_received(:warn).with(:web, "away_failed", error: "ArgumentError")
  end

  it "answers none without a hub, and where nothing can be written none for a report or a send, but says an open or a Close failed" do
    none = described_class.new(hub: nil, state_dir: state_dir)
    expect([none.report({ "look" => true, "touched_ms" => 0 }), none.open(desk), none.close, none.touch]).to eq([nil, nil, nil, nil])
    allow(Samagotchi::Log).to receive(:warn)
    FileUtils.mkdir_p(File.join(@tmp, "samagotchi", "web_away.lock"))
    expect([touch(60), away.touch]).to eq([nil, nil])
    expect(Samagotchi::Log).to have_received(:warn).with(:web, "away_failed", error: "Errno::EISDIR").twice
    expect { away.open(desk) }.to raise_error(described_class::Failed)
    expect { away.close }.to raise_error(described_class::Failed)
  end
end
