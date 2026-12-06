# frozen_string_literal: true

require "tmpdir"
require "spec_helper"
require "samagotchi/session_transition"
require "samagotchi/continue_intent"
require_relative "support/transition_holder"

# SessionTransition: a session's transition lock (continue.lock), the token
# a holding thread passes through, and the kernel probe.
RSpec.describe Samagotchi::SessionTransition do
  let(:state_dir) { Dir.mktmpdir("session-transition") }
  let(:low) { "aaaaaaaa-0000-4000-8000-000000000001" }
  let(:high) { "ffffffff-0000-4000-8000-000000000002" }
  let(:holders) { [] }

  after do
    holders.each do |pid|
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    ensure
      Process.wait(pid) rescue nil
    end
    FileUtils.rm_rf(state_dir)
  end

  def dir_of(id) = Samagotchi::Session.session_dir(id, state_dir: state_dir)
  def lock_file(id) = File.join(dir_of(id), described_class::LOCK)
  def held?(id) = described_class.held?(id, state_dir: state_dir)
  def shared(id, &) = described_class.shared(id, state_dir: state_dir, &)
  def exclusive(ids, **, &) = described_class.exclusive(ids, kind: :continue, state_dir: state_dir, **, &)

  # Another process holding +id+'s lock on its own descriptor (+mode+ a
  # flock mode), until the spec kills it.
  def hold_elsewhere(id, mode: "LOCK_EX")
    FileUtils.mkdir_p(dir_of(id))
    holders << spawn_lock_holder(dir_of(id), holding: <<~RUBY)
      $held = File.open(File.join(ARGV[0], #{described_class::LOCK.inspect}), File::RDWR | File::CREAT, 0o600)
      $held.flock(File::#{mode})
    RUBY
  end

  # +id+'s lock held exclusively on a descriptor of this process; the
  # example closes it.
  def raw_lock(id)
    FileUtils.mkdir_p(dir_of(id))
    File.open(lock_file(id), File::RDWR | File::CREAT, 0o600).tap { |file| file.flock(File::LOCK_EX) } # rubocop:disable Style/FileOpen -- held open on purpose, closed by the example
  end

  # The value of +block+ run on another thread.
  def on_other_thread(&)
    thread = Thread.new(&)
    thread.report_on_exception = false
    thread.value
  end

  it "keeps the lock file's name: an older chi's continue and delete honour continue.lock" do
    expect(described_class::LOCK).to eq("continue.lock")
    expect(Samagotchi::ContinueIntent::LOCK).to eq(described_class::LOCK)
  end

  describe ".exclusive" do
    it "holds the lock for the block, creating the folder, returns the block's value and lets go after" do
      result = exclusive([low]) do |token|
        expect(token).to eq(described_class::Token.new(ids: [low], kind: :continue))
        expect(held?(low)).to be(true)
        :done
      end

      expect(result).to eq(:done)
      expect(File.file?(lock_file(low))).to be(true)
      expect(held?(low)).to be(false)
      expect(described_class.holding?(low, state_dir: state_dir)).to be(false)
    end

    it "lets go when the block raises or returns early" do
      expect { exclusive([low]) { raise "boom" } }.to raise_error("boom")
      expect(held?(low)).to be(false)

      early = -> { exclusive([low]) { return :early } }
      expect(early.call).to eq(:early)
      expect(held?(low)).to be(false)
    end

    it "passes a thread's own hold through: a nested exclusive and a shared one don't touch the file" do
      exclusive([low]) do
        expect(described_class.holding?(low, state_dir: state_dir)).to be(true)
        expect(exclusive([low], deadline: 0) { :nested }).to eq(:nested)
        expect(shared(low) { |held| held }).to be(true)
        # Still held after the nested block: it took and let go nothing.
        expect(described_class.holding?(low, state_dir: state_dir)).to be(true)
        expect(held?(low)).to be(true)
      end
      expect(held?(low)).to be(false)
    end

    it "takes only the ids not held yet inside a hold, and lets go only those" do
      exclusive([low]) do
        exclusive([high, low]) do |token|
          expect(token.ids).to eq([low, high])
          expect(held?(high)).to be(true)
        end
        expect(held?(high)).to be(false)
        expect(described_class.holding?(low, state_dir: state_dir)).to be(true)
      end
    end

    it "is per thread: another thread is refused while one holds it" do
      exclusive([low]) do
        expect(on_other_thread { described_class.holding?(low, state_dir: state_dir) }).to be(false)
        expect(on_other_thread { shared(low) { |held| held } }).to be(false)
        expect { on_other_thread { exclusive([low], deadline: 0.05) { :never } } }
          .to raise_error(described_class::Busy) { |busy| expect(busy.session_id).to eq(low) }
      end
    end

    it "takes several ids in sorted order: the lowest first, the rest untouched when it is busy" do
      hold_elsewhere(low)

      expect { exclusive([high, low], deadline: 0) { :never } }
        .to raise_error(described_class::Busy) { |busy| expect(busy.session_id).to eq(low) }
      expect(File.exist?(lock_file(high))).to be(false)
    end

    it "lets go of the ids it took when a later one is busy" do
      hold_elsewhere(high)

      expect { exclusive([high, low], deadline: 0) { :never } }
        .to raise_error(described_class::Busy) { |busy| expect(busy.session_id).to eq(high) }
      expect(held?(low)).to be(false)
      expect(described_class.holding?(low, state_dir: state_dir)).to be(false)
    end

    it "raises Busy after its deadline while another process holds it, shared too, naming no holder it can't tell" do
      hold_elsewhere(low, mode: "LOCK_SH")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # A continue's taker meeting a shared holder (a send): not "being continued".
      expect { exclusive([low], deadline: 0.2) { :never } }.to raise_error(described_class::Busy) { |busy|
        expect(busy.kind).to be_nil
        expect(busy.message).to eq("session #{low[0, 8]} is busy with another change; try again in a moment")
      }
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 0.2
    end

    it "names the holder, not the taker: a continue meeting a delete's hold is told it is being deleted" do
      taken = Queue.new
      release = Queue.new
      deleter = Thread.new do
        described_class.exclusive([low], kind: :delete, state_dir: state_dir) do
          taken << true
          release.pop
        end
      end
      taken.pop

      expect { exclusive([low], deadline: 0.05) { :never } }.to raise_error(described_class::Busy) { |busy|
        expect(busy.kind).to eq(:delete)
        expect(busy.message).to eq("session #{low[0, 8]} is being deleted; try again in a moment")
      }
    ensure
      release&.push(true)
      deleter&.join
    end

    it "names the kind's words, a plain busy for any other" do
      expect(described_class::Busy.new(low, kind: :delete).message).to eq("session #{low[0, 8]} is being deleted; try again in a moment")
      expect(described_class::Busy.new(low).message)
        .to eq("session #{low[0, 8]} is busy with another change; try again in a moment")
    end

    describe ".holder and Busy.held" do
      def on_hold(kind:, ids: [low])
        taken = Queue.new
        release = Queue.new
        thread = Thread.new do
          described_class.exclusive(ids, kind: kind, state_dir: state_dir) do
            taken << true
            release.pop
          end
        end
        taken.pop
        yield
      ensure
        release&.push(true)
        thread&.join
      end

      def busy_words(id = low) = described_class::Busy.held(id, state_dir: state_dir).message

      it "reads the kind the exclusive holder recorded, and nothing once it lets go" do
        on_hold(kind: :delete) { expect(described_class.holder(low, state_dir: state_dir)).to eq(:delete) }
        expect(described_class.holder(low, state_dir: state_dir)).to be_nil
        expect(File.read(lock_file(low))).to eq("")
        on_hold(kind: :continue) { expect(described_class.holder(low, state_dir: state_dir)).to eq(:continue) }
      end

      it "tells no kind of a shared holder, a raw flock (an older chi's) or a kind it doesn't name" do
        shared(low) { expect(described_class.holder(low, state_dir: state_dir)).to be_nil }
        file = raw_lock(low)
        expect(described_class.holder(low, state_dir: state_dir)).to be_nil
        file.close
        File.write(lock_file(low), "delete")
        # Nobody holds it: a crash's leftover is not believed.
        expect(described_class.holder(low, state_dir: state_dir)).to be_nil
        on_hold(kind: :repair) { expect(described_class.holder(low, state_dir: state_dir)).to be_nil }
      ensure
        file&.close unless file&.closed?
      end

      it "names the holder in Busy's words: being deleted, being continued as the new link, else busy" do
        on_hold(kind: :delete) { expect(busy_words).to eq("session #{low[0, 8]} is being deleted; try again in a moment") }

        Samagotchi::ContinueIntent.write(File.join(dir_of(low), Samagotchi::ContinueIntent::FILE), successor_id: high,
                                                                                                  previously_archived: [])
        on_hold(kind: :continue, ids: [low, high]) do
          busy = described_class::Busy.held(low, state_dir: state_dir)
          expect(busy).to have_attributes(kind: :continue, successor_id: high)
          expect(busy.message).to eq("session #{low[0, 8]} is being continued as #{high}; try again in a moment")
        end
        # A delete holding it over a continue's leftover intent is a delete.
        on_hold(kind: :delete, ids: [low, high]) do
          expect(busy_words).to eq("session #{low[0, 8]} is being deleted; try again in a moment")
        end
        on_hold(kind: :continue) { expect(busy_words).to eq("session #{low[0, 8]} is being continued; try again in a moment") }
        FileUtils.rm_f(File.join(dir_of(low), Samagotchi::ContinueIntent::FILE))
        on_hold(kind: :repair) { expect(busy_words).to eq("session #{low[0, 8]} is busy with another change; try again in a moment") }
      end

      it "names a stop's and an archive's hold, and no continue under them over a crashed continue's intent" do
        FileUtils.mkdir_p(dir_of(low))
        Samagotchi::ContinueIntent.write(File.join(dir_of(low), Samagotchi::ContinueIntent::FILE), successor_id: high,
                                                                                                  previously_archived: [])
        { stop: "being stopped", archive: "being archived" }.each do |kind, words|
          # The successor's lock held too: a continue's in-flight shape, but the holder says it is no continue.
          on_hold(kind: kind, ids: [low, high]) do
            expect(described_class.holder(low, state_dir: state_dir)).to eq(kind)
            expect(Samagotchi::ContinueIntent.in_flight(low, state_dir: state_dir)).to be_nil
            busy = described_class::Busy.held(low, state_dir: state_dir)
            expect(busy).to have_attributes(kind: kind, successor_id: nil)
            expect(busy.message).to eq("session #{low[0, 8]} is #{words}; try again in a moment")
          end
        end
        on_hold(kind: :continue, ids: [low, high]) do
          expect(Samagotchi::ContinueIntent.in_flight(low, state_dir: state_dir)).to eq(high)
        end
      end
    end

    # A stop's take (refuse_transitions: true): a continue that names its
    # new link, a delete or an archive won't let go soon, so it is refused
    # at once; a short or unnamed hold is waited out to the deadline.
    describe "refuse_transitions:" do
      include TransitionHolder

      def stop_take(deadline:)
        described_class.exclusive([low], kind: :stop, state_dir: state_dir, deadline: deadline, refuse_transitions: true) { :taken }
      end

      it "refuses at once while a delete, an archive or a continue naming its new link holds it" do
        [{ kind: :delete }, { kind: :archive }, { successor: high }].each do |holder|
          holding_transition(low, state_dir: state_dir, **holder) do
            started = SpecWaiting.mono
            expect { stop_take(deadline: 5) }.to raise_error(described_class::Busy) { |busy|
              expect(busy.transition?).to be(true)
              expect(busy.taker).to eq(:stop)
            }
            expect(SpecWaiting.mono - started).to be < time_bound(1, below: 5)
          end
          FileUtils.rm_f(File.join(dir_of(low), Samagotchi::ContinueIntent::FILE))
        end
      end

      it "waits to the deadline for a holder that names no transition (an older chi's, a continue with no new link yet)" do
        [{}, { kind: :continue }].each do |holder|
          holding_transition(low, state_dir: state_dir, **holder) do
            started = SpecWaiting.mono
            expect { stop_take(deadline: 0.3) }.to raise_error(described_class::Busy) { |busy|
              expect(busy.transition?).to be(false)
            }
            expect(SpecWaiting.mono - started).to be >= 0.3
          end
        end
      end

      it "takes it once a shared holder lets go" do
        free = Queue.new
        sender = Thread.new do
          shared(low) do
            free << true
            sleep 0.2 # sleep-ok: a send's check and write, held a moment
          end
        end
        free.pop

        expect(stop_take(deadline: 5)).to eq(:taken)
        join!(sender, "the send's shared hold")
      end

      it "passes through a hold this thread already has" do
        described_class.exclusive([low], kind: :delete, state_dir: state_dir) do
          expect(stop_take(deadline: 0)).to eq(:taken)
        end
      end

      it "refuses a blocking take (no deadline)" do
        expect { described_class.exclusive([low], kind: :stop, state_dir: state_dir, refuse_transitions: true) { :never } }
          .to raise_error(ArgumentError, /deadline/)
      end
    end

    describe "Busy's words for a stop" do
      include TransitionHolder

      it "tells a stop what holds it and what to do, and keeps the retry words for every other taker" do
        busy = ->(**opts) { described_class::Busy.new(low, taker: :stop, **opts) }
        short = low[0, 8]
        expect(busy.call(kind: :delete).message).to eq("session #{short} is being deleted")
        expect(busy.call(kind: :archive).message).to eq("session #{short} is being archived")
        expect(busy.call(kind: :continue, successor_id: high).message)
          .to eq("session #{short} is being continued as #{high}: stop that one")
        expect(busy.call(kind: nil).message).to eq("session #{short} is busy with another change; try again in a moment")
        expect(busy.call(kind: :continue).message).to eq("session #{short} is being continued; try again in a moment")
        expect(busy.call(kind: :stop).message).to eq("session #{short} is being stopped; try again in a moment")

        expect(busy.call(kind: :delete).retry_message).to eq("session #{short} is being deleted; try again in a moment")
        expect(described_class::Busy.new(low, kind: :delete).message).to eq("session #{short} is being deleted; try again in a moment")
        expect(described_class::Busy.new(low, kind: :continue, successor_id: high).message)
          .to eq("session #{short} is being continued as #{high}; try again in a moment")
      end

      it "tells a transition apart: a delete, an archive, a continue with its new link" do
        expect(described_class::Busy.new(low, kind: :delete).transition?).to be(true)
        expect(described_class::Busy.new(low, kind: :archive).transition?).to be(true)
        expect(described_class::Busy.new(low, kind: :continue, successor_id: high).transition?).to be(true)
        expect(described_class::Busy.new(low, kind: :continue).transition?).to be(false)
        expect(described_class::Busy.new(low, kind: :stop).transition?).to be(false)
        expect(described_class::Busy.new(low).transition?).to be(false)
      end

      it "is built by .held with the taker" do
        holding_transition(low, state_dir: state_dir, kind: :delete) do
          busy = described_class::Busy.held(low, state_dir: state_dir, taker: :stop)
          expect(busy).to have_attributes(kind: :delete, taker: :stop)
          expect(busy.message).to eq("session #{low[0, 8]} is being deleted")
        end
      end
    end

    it "takes the lock once the other holder lets go within the deadline" do
      other = raw_lock(low)
      waiter = Thread.new { exclusive([low], deadline: 5) { :taken } }

      expect(waiter.join(0.2)).to be_nil
      other.close
      expect(waiter.value).to eq(:taken)
    ensure
      other&.close unless other&.closed?
    end

    it "blocks with no deadline until the lock is free" do
      other = raw_lock(low)
      waiter = Thread.new { exclusive([low]) { :taken } }

      expect(waiter.join(0.2)).to be_nil
      other.close
      expect(waiter.value).to eq(:taken)
    ensure
      other&.close unless other&.closed?
    end

    it "refuses an id that isn't a session id" do
      expect { exclusive(["../x"]) { :never } }.to raise_error(ArgumentError, /not a session id/)
    end
  end

  describe ".try_exclusive" do
    def try(id) = described_class.try_exclusive(id, kind: :repair, state_dir: state_dir) { |token| token }

    it "holds it once, and yields nil when anyone holds it: this thread too, another process" do
      FileUtils.mkdir_p(dir_of(low))
      expect(try(low)).to eq(described_class::Token.new(ids: [low], kind: :repair))
      expect(exclusive([low]) { try(low) }).to be_nil

      hold_elsewhere(high)
      expect(try(high)).to be_nil
    end

    it "creates no folder: a gone one raises ENOENT" do
      expect { try(low) }.to raise_error(Errno::ENOENT)
      expect(Dir.exist?(dir_of(low))).to be(false)
    end
  end

  describe ".shared" do
    def save_session
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.save(state_dir: state_dir)
      session.id
    end

    it "is true and creates the lock in a saved session's folder, false for an id that isn't one" do
      id = save_session

      expect(shared(id) { |held| [held, held?(id)] }).to eq([true, false])
      expect(File.file?(lock_file(id))).to be(true)
      expect(shared("../x") { |held| held }).to be(false)
    end

    # S6: a delete that went before the hold must not get its folder back.
    it "makes no folder for a session that is gone: nothing held, true" do
      expect(shared(low) { |held| [held, File.exist?(dir_of(low))] }).to eq([true, false])
      expect(File.exist?(dir_of(low))).to be(false)
    end

    it "takes back the lock it made when the session's file is gone by the end of the block" do
      id = save_session
      shared(id) do |held|
        expect(held).to be(true)
        FileUtils.rm_f(File.join(state_dir, "#{id}.json"))
      end

      expect(File.exist?(dir_of(id))).to be(false)
    end

    it "removes a split generation when it takes back a lock for a deleted session" do
      id = save_session
      generation = Dir.glob(File.join(dir_of(id), "messages-*.jsonl")).fetch(0)

      shared(id) { FileUtils.rm_f(Samagotchi::Session.session_file(id, state_dir: state_dir)) }

      expect(File).not_to exist(generation)
      expect(File.exist?(dir_of(id))).to be(false)
    end

    it "is false while another process holds it exclusively, true beside another shared hold" do
      hold_elsewhere(low)
      hold_elsewhere(high, mode: "LOCK_SH")

      expect(shared(low) { |held| held }).to be(false)
      expect(shared(high) { |held| held }).to be(true)
    end

    # A peer's chi behind the mailbox door sees the sessions folder read-only.
    it "holds an existing lock read-only when the folder can't be written, and nothing when there is none" do
      hold_elsewhere(low)
      FileUtils.mkdir_p(dir_of(high))
      FileUtils.chmod("a-w", [dir_of(low), lock_file(low), dir_of(high)])

      expect(shared(low) { |held| held }).to be(false)
      expect(shared(high) { |held| held }).to be(true)
      expect(File.exist?(lock_file(high))).to be(false)
    ensure
      FileUtils.chmod("u+w", [dir_of(low), lock_file(low), dir_of(high)].select { |f| File.exist?(f) })
    end
  end

  describe ".forget" do
    def save(id)
      Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: state_dir)
                         .tap { |session| session.id = id }.save(state_dir: state_dir)
    end

    it "takes back the lock file of a session with no file, and its folder when that empties it" do
      exclusive([low]) { nil }
      expect(File.exist?(lock_file(low))).to be(true)

      expect(described_class.forget(low, state_dir: state_dir)).to be(true)
      expect(Dir.exist?(dir_of(low))).to be(false)
    end

    it "keeps a folder with more in it, taking only the lock" do
      exclusive([low]) { File.write(File.join(dir_of(low), "note.json"), "{}") }

      expect(described_class.forget(low, state_dir: state_dir)).to be(true)
      expect(Dir.children(dir_of(low))).to eq(["note.json"])
    end

    it "leaves a saved session's lock, one held elsewhere, and one this thread holds" do
      save(low)
      exclusive([low]) { nil }
      expect(described_class.forget(low, state_dir: state_dir)).to be(false)
      expect(File.exist?(lock_file(low))).to be(true)

      held = raw_lock(high)
      expect(described_class.forget(high, state_dir: state_dir)).to be(false)
      expect(File.exist?(lock_file(high))).to be(true)
      held.close

      exclusive([high]) { expect(described_class.forget(high, state_dir: state_dir)).to be(false) }
      expect(File.exist?(lock_file(high))).to be(true)
    end

    it "is false for no lock file, or an id that isn't one" do
      expect(described_class.forget(low, state_dir: state_dir)).to be(false)
      expect(described_class.forget("../x", state_dir: state_dir)).to be(false)
    end
  end

  describe ".held?" do
    it "is a kernel probe: true inside this thread's own hold (the registry is not read)" do
      exclusive([low]) { expect(held?(low)).to be(true) }
    end

    it "is true for another process's hold, false for a shared one or none" do
      hold_elsewhere(low)
      hold_elsewhere(high, mode: "LOCK_SH")

      expect(held?(low)).to be(true)
      expect(held?(high)).to be(false)
    end

    it "creates nothing for a session with no folder or lock file" do
      expect(held?(low)).to be(false)
      expect(held?("../x")).to be(false)
      expect(Dir.exist?(dir_of(low))).to be(false)
    end
  end
end
