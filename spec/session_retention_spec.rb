# frozen_string_literal: true

require "tmpdir"
require "json"
require "spec_helper"
require_relative "support/transition_holder"
require "samagotchi/session_retention"
require "samagotchi/owner_lock"
require "samagotchi/schedules"
require_relative "support/task_dirs"
require "samagotchi/grants"

RSpec.describe Samagotchi::SessionRetention do
  let(:root) { Dir.mktmpdir("session-retention-spec") }
  let(:tmpdir) { File.join(root, "sessions").tap { |path| FileUtils.mkdir_p(path) } }

  after { FileUtils.rm_rf(root) }

  describe ".apply" do
    context "background tasks" do
      include TaskDirs

      around { |example| with_task_dir { |dir| @task_root = dir and example.run } }

      def session_with_task(record)
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: @task_root)
        session.messages << { role: "tool_response", content: "[task_create]\ntask_id: #{record.id}" }
        session.save(state_dir: tmpdir)
        session
      end

      it "stops an expired session's verified task and logs its id without its command" do
        runtime = Samagotchi::Tools::TaskRuntime
        record, error = runtime.create_task("sleep 30 # private-command")
        raise error if error

        session = session_with_task(record)
        path = Samagotchi::Session.session_file(session.id, state_dir: tmpdir)
        data = JSON.parse(File.read(path))
        data["updated_at"] = (Time.now - (20 * 86_400)).iso8601(3)
        File.write(path, JSON.generate(data))
        allow(Samagotchi::Log).to receive(:info).and_call_original

        result = described_class.sweep_if_due(state_dir: tmpdir)

        expect(result[:deleted]).to include(session.id)
        expect(runtime.load_record(record.id)).to have_attributes(status: "stopped", stop_reason: "stopped_by_retention")
        expect(Samagotchi::Log).to have_received(:info)
          .with(:worker, "retention_task_stopped", sid: session.id, task_id: record.id).once
        expect(Samagotchi::Log).to have_received(:info)
          .with(:worker, "retention_pruned", hash_including(echo: include("stopped 1 background tasks"))).once
      end

      it "leaves an unverified task alive and logs why it was not stopped" do
        runtime = Samagotchi::Tools::TaskRuntime
        pid = Process.spawn("sleep", "30", pgroup: true)
        record = Samagotchi::Tools::TaskRecord.from_file(
          "id" => runtime.generate_task_id, "command" => "private-command", "status" => "running", "pid" => pid
        )
        runtime.write_record(record)
        session = session_with_task(record)
        allow(Samagotchi::Log).to receive(:warn).and_call_original

        result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, any_age: true)

        expect(result[:deleted]).to include(session.id)
        expect(Process.waitpid(pid, Process::WNOHANG)).to be_nil
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:worker, "retention_task_not_stopped", sid: session.id, task_id: record.id, why: :unverified).once
      ensure
        if pid
          Process.kill("KILL", -pid) rescue nil
          Process.wait(pid) rescue nil
        end
        FileUtils.rm_f(Samagotchi::TaskFiles.metadata_path(record.id)) if record
      end

      it "never logs malformed task record contents while checking retention" do
        id = Samagotchi::Tools::TaskRuntime.generate_task_id
        FileUtils.mkdir_p(Samagotchi::TaskFiles.task_dir_for(id))
        File.write(Samagotchi::TaskFiles.metadata_path(id), '{"command":SECRET_PRIVATE_COMMAND}')
        session = session_with_task(Samagotchi::Tools::TaskRecord.from_file("id" => id))
        warnings = []
        allow(Samagotchi::Log).to receive(:warn) { |*args, **fields| warnings << [args, fields] }

        listing = Samagotchi::SessionManager::RunningTasks.of([session.id], state_dir: tmpdir)
        described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, any_age: true)

        expect(warnings.inspect).not_to include("SECRET_PRIVATE_COMMAND")
        expect(listing.unreadable.map(&:id)).to eq([id])
        expect(warnings.map { |args, _| args.last }).to include("retention_task_not_stopped")
      end
    end

    it "purges session-scoped logs once for a batch of deleted sessions" do
      sessions = Array.new(3) do
        Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                        test_run: true).tap { |s| s.save(state_dir: tmpdir) }
      end
      ids = sessions.map(&:id)
      expect(Samagotchi::SystemOne::Runs).to receive(:purge_sessions).once do |purged, sessions_dir:|
        expect(purged).to match_array(ids)
        expect(sessions_dir).to eq(tmpdir)
      end
      expect(Samagotchi::ContextCandidatesLog).to receive(:purge_sessions).once do |purged, state_dir:|
        expect(purged).to match_array(ids)
        expect(state_dir).to eq(tmpdir)
      end

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, any_age: true)

      expect(result[:deleted]).to match_array(ids)
    end

    it "with any_age deletes every eligible session however new, still keeping live and keep_status ones" do
      mk = ->(**attrs) { Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: true).tap { |x| attrs.each { |k, v| x.public_send("#{k}=", v) }; x.save(state_dir: tmpdir) } }
      fresh = mk.call
      running = mk.call(status: "running")
      live = mk.call
      other = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: false).tap { |x| x.save(state_dir: tmpdir) }

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, keep_status: ["running"], test_only: true,
                                     any_age: true, alive_check: ->(id) { id == live.id })

      expect(result[:deleted]).to eq([fresh.id])
      expect(result[:kept]).to contain_exactly(running.id, live.id)
      expect(File.exist?(File.join(tmpdir, "#{other.id}.json"))).to be true
    end

    it "removes a pruned session's plugin state (plugins/<bundle>/sessions/<id>.json)" do
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: true)
      s.save(state_dir: tmpdir)
      state = File.join(Samagotchi::Paths.state_dir, "plugins", "check-in", "sessions", "#{s.id}.json")
      FileUtils.mkdir_p(File.dirname(state))
      File.write(state, "{}")

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, test_only: true, any_age: true)

      expect(result[:deleted]).to eq([s.id])
      expect(File.exist?(state)).to be false
    ensure
      FileUtils.rm_rf(File.join(Samagotchi::Paths.state_dir, "plugins"))
    end

    it "removes a pruned session's attached context" do
      require "samagotchi/context_sources"
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: true)
      s.save(state_dir: tmpdir)
      loc = Samagotchi::ContextSources.session_location(s.id, state_dir: tmpdir)
      loc.mute("pr-1")

      described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, test_only: true, any_age: true)

      expect(Dir.exist?(loc.dir)).to be false
    ensure
      FileUtils.rm_rf(loc.dir) if loc
    end

    it "ends participants and purges System 1 runs and candidate records" do
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                                test_run: true)
      session.save(state_dir: tmpdir)
      grants = Samagotchi::Grants.new(Samagotchi::Grants.path(state_dir: tmpdir))
      issued = Samagotchi::Participants.invite(grants, session_id: session.id, name: "Sam", state_dir: tmpdir)
      runs_store = Samagotchi::SystemOne::RunsStore.new(File.dirname(tmpdir))
      runs = Samagotchi::SystemOne::Runs.new(store: runs_store)
      question = Samagotchi::SystemOne::Question.new(id: "allow", type: :noul, instructions: "Allow?")
      runs.record(id: "approvals.allow/one", judgment: "approvals.allow", questions: [question], state: "git push",
                  session_id: session.id)
      Samagotchi::ContextCandidatesLog.event("proposed", session_id: session.id, name: "candidate", state_dir: tmpdir)

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, test_only: true, any_age: true)

      expect(result[:deleted]).to eq([session.id])
      expect(grants.lookup(issued.token).state(Time.now)).to eq(:revoked)
      expect(runs_store.lines("approvals.allow")).to be_empty
      expect(Samagotchi::ContextCandidatesLog.log_for(tmpdir).records).to be_empty
    end

    it "deletes sessions older than days" do
      s_old = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s_old.save(state_dir: tmpdir)
      # fake old updated_at
      old_time = (Time.now - (20 * 86_400)).iso8601(3)
      path_old = File.join(tmpdir, "#{s_old.id}.json")
      data = JSON.parse(File.read(path_old))
      data["updated_at"] = old_time
      data["created_at"] = old_time
      File.write(path_old, JSON.generate(data))

      s_new = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s_new.save(state_dir: tmpdir)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, dry_run: false)
      expect(result[:deleted]).to include(s_old.id)
      expect(result[:kept]).to include(s_new.id)
      expect(File.exist?(path_old)).to be false
      expect(File.exist?(File.join(tmpdir, "#{s_new.id}.json"))).to be true
    end

    it "ages and counts a broken session (its messages file short) like any other, never as left empty" do
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") do
        broken = lambda do |age_days|
          session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                                    messages: [{ role: "user", content: "hi" }])
          session.save(state_dir: tmpdir)
          path = File.join(tmpdir, "#{session.id}.json")
          data = JSON.parse(File.read(path))
          data["updated_at"] = data["created_at"] = (Time.now - (age_days * 86_400)).iso8601(3)
          File.write(path, JSON.generate(data))
          generation = File.join(tmpdir, session.id, data.dig("messages_log", "file"))
          File.truncate(generation, File.size(generation) - 1)
          File.utime(Time.now - 7200, Time.now - 7200, path)
          session
        end
        old = broken.call(20)
        fresh = broken.call(0)
        expect(Samagotchi::Session.list(state_dir: tmpdir).map(&:damaged)).to all(be_a(String))
        empty = ->(id) { Samagotchi::SessionManager.empty_session?(id, state_dir: tmpdir, default_model: "gemma4") }

        result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, empty_check: empty)

        expect(result[:deleted]).to eq([old.id])
        expect(result[:kept]).to eq([fresh.id])
        expect(File).not_to exist(File.join(tmpdir, old.id))
        expect(described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, empty_check: empty)[:deleted]).to be_empty
      end
    end

    it "keeps the resolved target of an enabled schedule" do
      sessions_dir = File.join(tmpdir, "sessions")
      FileUtils.mkdir_p(sessions_dir)
      scheduled = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      scheduled.save(state_dir: sessions_dir)
      Samagotchi::Schedules.new(state_dir: sessions_dir).add(
        target: scheduled.id, prompt: "Audit", recurrence: Samagotchi::Schedules.recurrence(every: "1h")
      )

      result = described_class.apply(state_dir: sessions_dir, days: 0, max_count: 0, any_age: true)

      expect(result[:kept]).to include(scheduled.id)
      expect(result[:deleted]).not_to include(scheduled.id)
      expect(File.exist?(File.join(sessions_dir, "#{scheduled.id}.json"))).to be true
    end

    it "keeps a schedule's stored anchor and head as well as its resolved target" do
      sessions_dir = File.join(tmpdir, "sessions")
      FileUtils.mkdir_p(sessions_dir)
      anchor = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      anchor.save(state_dir: sessions_dir)
      head = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      head.continues = anchor.id
      head.save(state_dir: sessions_dir)
      target = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      target.continues = head.id
      target.save(state_dir: sessions_dir)
      schedules = Samagotchi::Schedules.new(state_dir: sessions_dir)
      schedules.add(target: anchor.id, prompt: "Audit", recurrence: Samagotchi::Schedules.recurrence(every: "1h"))
      data = JSON.parse(File.read(schedules.path))
      data.fetch("schedules").first["head"] = head.id
      File.write(schedules.path, JSON.generate(data))

      result = described_class.apply(state_dir: sessions_dir, days: 0, max_count: 0, any_age: true)

      expect(result[:kept]).to include(anchor.id, head.id, target.id)
      expect(result[:deleted]).not_to include(anchor.id, head.id, target.id)
    end

    def save_aged(status:, days_old: 20)
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s.status = status
      s.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{s.id}.json")
      data = JSON.parse(File.read(path))
      data["updated_at"] = (Time.now - (days_old * 86_400)).iso8601(3)
      data["created_at"] = data["updated_at"]
      File.write(path, JSON.generate(data))
      [s, path]
    end

    # status is turn state; a live owner is what protects a session in use.
    it "prunes an old session left 'running' by a dead worker" do
      s_old, path_old = save_aged(status: Samagotchi::Session::STATUS_RUNNING)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500)
      expect(result[:deleted]).to include(s_old.id)
      expect(File.exist?(path_old)).to be false
    end

    it "keeps an old session with a live owner" do
      s_old, path_old = save_aged(status: Samagotchi::Session::STATUS_IDLE)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(id) { id == s_old.id })
      expect(result[:kept]).to include(s_old.id)
      expect(File.exist?(path_old)).to be true
    end

    it "keeps an old session whose owner check raises" do
      s_old, path_old = save_aged(status: Samagotchi::Session::STATUS_IDLE)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(_) { raise Errno::EACCES })
      expect(result[:kept]).to include(s_old.id)
      expect(File.exist?(path_old)).to be true
    end

    it "goes by the file's time when updated_at doesn't parse" do
      session, path = save_aged(status: Samagotchi::Session::STATUS_IDLE)
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("updated_at" => "garbage")))

      expect(described_class.apply(state_dir: tmpdir, days: 14, max_count: 500)[:kept]).to include(session.id)
      expect(File.exist?(path)).to be true

      File.utime(Time.now, Time.now - (20 * 86_400), path)
      expect(described_class.apply(state_dir: tmpdir, days: 14, max_count: 500)[:deleted]).to include(session.id)
    end

    it "still honors an explicit keep_status" do
      s_old, = save_aged(status: Samagotchi::Session::STATUS_RUNNING)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, keep_status: ["running"])
      expect(result[:kept]).to include(s_old.id)
    end

    it "respects max_count overflow (deletes beyond limit)" do
      3.times do
        s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        s.save(state_dir: tmpdir, now: next_stamp)
      end
      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 2)
      expect(result[:deleted].size).to eq(1)
      expect(result[:kept].size).to eq(2)
    end

    it "supports dry_run without deleting" do
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{s.id}.json")
      data = JSON.parse(File.read(path))
      data["updated_at"] = (Time.now - (20 * 86_400)).iso8601(3)
      File.write(path, JSON.generate(data))
      result = described_class.apply(state_dir: tmpdir, days: 14, dry_run: true)
      expect(result[:deleted]).to include(s.id)
      expect(File.exist?(path)).to be true
    end

    it "deletes a session left empty whatever its age, also when retaining forever" do
      empty = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      empty.save(state_dir: tmpdir)
      used = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      used.save(state_dir: tmpdir)

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, empty_check: ->(id) { id == empty.id })

      expect(result[:deleted]).to eq([empty.id])
      expect(result[:kept]).to eq([used.id])
    end

    it "keeps a session left empty that a live owner has" do
      empty = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      empty.save(state_dir: tmpdir)

      result = described_class.apply(state_dir: tmpdir, empty_check: ->(_) { true }, alive_check: ->(_) { true })

      expect(result[:kept]).to eq([empty.id])
    end

    it "only deletes when json present (skips orphan dirs)" do
      s = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      s.save(state_dir: tmpdir)
      FileUtils.mkdir_p(File.join(tmpdir, "orphan-dir"))
      described_class.apply(state_dir: tmpdir, days: 0, max_count: 0)
      # orphan dir should not be counted as deleted/skipped as it's not a session
      expect(Dir.exist?(File.join(tmpdir, "orphan-dir"))).to be true
    end

    it "filters test_only" do
      s_test = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: true)
      s_test.save(state_dir: tmpdir)
      s_real = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp", test_run: false)
      s_real.save(state_dir: tmpdir)
      # make both old
      [s_test, s_real].each do |s|
        p = File.join(tmpdir, "#{s.id}.json")
        d = JSON.parse(File.read(p))
        d["updated_at"] = (Time.now - (20 * 86_400)).iso8601(3)
        File.write(p, JSON.generate(d))
      end
      result = described_class.apply(state_dir: tmpdir, days: 14, test_only: true)
      expect(result[:deleted]).to include(s_test.id)
      expect(result[:deleted]).not_to include(s_real.id)
    end
  end

  describe ".prune and sessions left empty" do
    let(:model) { Samagotchi::ModelProfile.required_model_name(nil) }
    let(:hour_ago) { Time.now - described_class::EMPTY_GRACE_SECONDS - 60 }

    def saved(age: hour_ago, &block)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: model, working_directory: "/tmp")
      block&.call(session)
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      File.utime(age, age, path)
      session
    end

    def orphan(name, files: %w[owner.lock], age: hour_ago)
      dir = File.join(tmpdir, name)
      FileUtils.mkdir_p(dir)
      files.each do |file|
        FileUtils.mkdir_p(File.dirname(File.join(dir, file)))
        File.write(File.join(dir, file), "")
      end
      File.utime(age, age, dir)
      dir
    end

    it "deletes an empty session an hour old, keeps a fresh one and one with a conversation" do
      old_empty = saved
      fresh_empty = saved(age: Time.now)
      used = saved { |s| s.messages << { role: "user", content: "hi" } }

      result = described_class.prune(state_dir: tmpdir)

      expect(result[:deleted]).to eq([old_empty.id])
      expect(result[:kept]).to contain_exactly(fresh_empty.id, used.id)
    end

    it "logs one session_deleted for each session it takes, none for a leftover folder" do
      old_empty = saved
      orphan("0000-orphan")
      allow(Samagotchi::Log).to receive(:info).and_call_original

      expect(described_class.prune(state_dir: tmpdir)[:deleted]).to contain_exactly(old_empty.id, "0000-orphan")

      expect(Samagotchi::Log).to have_received(:info).with(:worker, "session_deleted", sid: old_empty.id).once
      expect(Samagotchi::Log).not_to have_received(:info).with(:worker, "session_deleted", sid: "0000-orphan")
    end

    it "keeps them all with session.keep_empty" do
      allow(Samagotchi::SessionManager).to receive(:discard_empty?).and_return(false)
      old_empty = saved
      dir = orphan("0000-orphan")

      result = described_class.prune(state_dir: tmpdir)

      expect(result[:kept]).to eq([old_empty.id])
      expect(Dir.exist?(dir)).to be(true)
    end

    it "removes an old orphan directory with only the skeleton, not one with input or a fresh one" do
      skeleton = orphan("0000-skeleton", files: %w[owner.lock pid])
      with_input = orphan("0000-input", files: %w[input/1.json])
      fresh = orphan("0000-fresh", age: Time.now)

      result = described_class.prune(state_dir: tmpdir, dry_run: true)
      expect(result[:deleted]).to eq(["0000-skeleton"])
      expect(Dir.exist?(skeleton)).to be(true)

      described_class.prune(state_dir: tmpdir)
      expect(Dir.exist?(skeleton)).to be(false)
      expect(Dir.exist?(with_input)).to be(true)
      expect(Dir.exist?(fresh)).to be(true)
    end

    # The orphan check, then a start or a worker taking the folder before the
    # removal (check-then-act): it removes through SessionManager.remove_files,
    # which reads both again under the owner lock, so the folder stays.
    describe "a start racing the orphan prune" do
      let(:id) { "0000-racing" }
      let!(:dir) { orphan(id, files: %w[owner.lock pid]) }
      let(:lock) { [] }

      after { lock.each(&:release) }

      # Runs +start+ right after the prune's last look (starting?) at +id+.
      def after_the_check(&)
        allow(described_class).to receive(:starting?).and_wrap_original do |original, sid, sd|
          original.call(sid, sd).tap { |answer| yield if sid == id && !answer }
        end
      end

      it "keeps the folder of a session marked starting after the check" do
        after_the_check { Samagotchi::StartingMarker.mark(id, state_dir: tmpdir) }

        result = described_class.prune(state_dir: tmpdir)

        expect(result[:deleted]).not_to include(id)
        expect(Dir.exist?(dir)).to be(true)
      end

      it "keeps the folder of a session whose worker took its lock after the check" do
        after_the_check { lock << Samagotchi::OwnerLock.acquire(dir, kind: "worker") }

        result = described_class.prune(state_dir: tmpdir)

        expect(result[:deleted]).not_to include(id)
        expect(Dir.exist?(dir)).to be(true)
      end

      # Nothing took the lock or marked a start, yet the session was written
      # meanwhile (its file saved, or a turn's content in its folder): read
      # again under the lock, it is no orphan any more.
      it "keeps a session whose file was saved after the check" do
        path = File.join(tmpdir, "#{id}.json")
        after_the_check { File.write(path, "{}") }

        result = described_class.prune(state_dir: tmpdir)

        expect(result[:deleted]).not_to include(id)
        expect(File.exist?(path)).to be(true)
        expect(Dir.exist?(dir)).to be(true)
      end

      it "keeps a folder that got content after the check" do
        after_the_check { File.write(File.join(dir, "work.txt"), "kept") }

        result = described_class.prune(state_dir: tmpdir)

        expect(result[:deleted]).not_to include(id)
        expect(File.read(File.join(dir, "work.txt"))).to eq("kept")
      end

      it "removes an orphan with no owner.lock yet (the lock's own file is no content)" do
        FileUtils.rm_f(File.join(dir, "owner.lock"))
        File.utime(hour_ago, hour_ago, dir)

        expect(described_class.prune(state_dir: tmpdir)[:deleted]).to eq([id])
        expect(Dir.exist?(dir)).to be(false)
      end

      it "removes an orphan nobody took through remove_files, purging its runs once" do
        allow(Samagotchi::SessionManager).to receive(:remove_files).and_call_original
        allow(Samagotchi::SessionManager).to receive(:purge_removal_stores).and_call_original

        result = described_class.prune(state_dir: tmpdir)

        expect(result[:deleted]).to eq([id])
        expect(Dir.exist?(dir)).to be(false)
        expect(Samagotchi::SessionManager).to have_received(:remove_files)
          .with(id, File.join(tmpdir, "#{id}.json"), dir, state_dir: tmpdir, purge_runs: false, still: Proc,
                running_tasks: have_attributes(mode: :stop, by: "retention"))
        expect(Samagotchi::SessionManager).to have_received(:purge_removal_stores).with([id], state_dir: tmpdir)
      end
    end

    # A single broken file must not stop the whole sweep: an orphan dir whose
    # analytics.json (or cards.json) can't be read is kept like any other
    # not-empty folder, and prune goes on with the rest.
    it "keeps (and doesn't crash on) an orphan dir whose analytics.json is corrupt" do
      corrupt = orphan("0000-corrupt-analytics", files: %w[owner.lock pid])
      File.write(File.join(corrupt, "analytics.json"), "{not json")
      # writing a file updates the dir mtime; age it again so the sweep reaches it
      File.utime(hour_ago, hour_ago, corrupt)

      result = described_class.prune(state_dir: tmpdir, dry_run: true)

      expect(result[:deleted]).not_to include("0000-corrupt-analytics")
      expect(Dir.exist?(corrupt)).to be(true)
    end

    it "keeps (and doesn't crash on) an orphan dir whose cards.json is corrupt" do
      corrupt = orphan("0000-corrupt-cards", files: %w[owner.lock pid])
      File.write(File.join(corrupt, "cards.json"), "{not json")
      File.utime(hour_ago, hour_ago, corrupt)

      result = described_class.prune(state_dir: tmpdir, dry_run: true)

      expect(result[:deleted]).not_to include("0000-corrupt-cards")
      expect(Dir.exist?(corrupt)).to be(true)
    end

    describe "an orphan dir holding an analytics.json with turns (its session file gone)" do
      let(:old) { Time.now - (15 * 86_400) }

      def analytics_orphan(name, age:, files: %w[owner.lock])
        orphan(name, files: files, age: age).tap do |dir|
          analytics = File.join(dir, "analytics.json")
          File.write(analytics, JSON.generate("turn_records" => [{ "id" => "t1", "status" => "completed" }]))
          File.utime(age, age, analytics)
          File.utime(age, age, dir)
        end
      end

      it "is removed once older than the retention window; a younger one, or one with any other file, stays" do
        gone = analytics_orphan("0000-analytics-old", age: old)
        young = analytics_orphan("0000-analytics-young", age: Time.now - (13 * 86_400))
        with_input = analytics_orphan("0000-analytics-input", age: old, files: %w[owner.lock input/1.json])
        with_other = analytics_orphan("0000-analytics-extra", age: old, files: %w[owner.lock session.md])

        result = described_class.prune(state_dir: tmpdir, days: 14, dry_run: true)
        expect(result[:deleted]).to eq(["0000-analytics-old"])
        expect(Dir.exist?(gone)).to be(true)

        expect(described_class.prune(state_dir: tmpdir, days: 14)[:deleted]).to eq(["0000-analytics-old"])
        expect(Dir.exist?(gone)).to be(false)
        expect([young, with_input, with_other].map { |dir| Dir.exist?(dir) }).to all(be(true))
      end

      it "stays with retention off (days 0), while its owner holds it, and with an analytics.json that doesn't read" do
        kept = analytics_orphan("0000-analytics-forever", age: old)
        expect(described_class.prune(state_dir: tmpdir, days: 0)[:deleted]).to be_empty

        owned = analytics_orphan("0000-analytics-owned", age: old)
        lock = Samagotchi::OwnerLock.acquire(owned, kind: "worker")
        File.utime(old, old, owned)
        broken = orphan("0000-analytics-broken", age: old)
        File.write(File.join(broken, "analytics.json"), "[1]")
        File.utime(old, old, File.join(broken, "analytics.json"))
        File.utime(old, old, broken)

        expect(described_class.prune(state_dir: tmpdir, days: 14)[:deleted]).to eq(["0000-analytics-forever"])
        expect(Dir.exist?(kept)).to be(false)
        expect([owned, broken].map { |dir| Dir.exist?(dir) }).to all(be(true))
      ensure
        lock&.release
      end

      it "is not what SessionManager.empty_session_dir? calls empty (that stays: never had a turn)" do
        dir = analytics_orphan("0000-analytics-pred", age: old)

        expect(Samagotchi::SessionManager.empty_session_dir?(dir)).to be(false)
        expect(Samagotchi::SessionManager.analytics_only_dir?(dir)).to be(true)
      end
    end

    it "deletes a leftover scratch session whatever its age, keeping one a terminal's one-shot still owns" do
      scratch = lambda do |s|
        s.messages << { role: "user", content: "hi" }
        s.scratch = true
      end
      past_start = Time.now - 60
      leftover = saved(age: past_start, &scratch)
      running = saved(age: past_start, &scratch)
      lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(running.id, state_dir: tmpdir), kind: "tui")

      # keep_status running doesn't save a leftover: nobody runs it.
      Samagotchi::Session.load(leftover.id, state_dir: tmpdir).tap { |s| s.status = Samagotchi::Session::STATUS_RUNNING }.save(state_dir: tmpdir)
      File.utime(past_start, past_start, File.join(tmpdir, "#{leftover.id}.json"))
      result = described_class.prune(state_dir: tmpdir, keep_status: "running")

      expect(result[:deleted]).to eq([leftover.id])
      expect(File.exist?(File.join(tmpdir, "#{leftover.id}.json"))).to be(false)
      expect(Dir.exist?(File.join(tmpdir, leftover.id))).to be(false)
      expect(File.exist?(File.join(tmpdir, "#{running.id}.json"))).to be(true)
    ensure
      lock&.release
    end
  end

  # A session whose worker is being started (StartingMarker: every spawn
  # marks it, `chi scratch`'s before its file is saved) has no owner yet: a
  # sweep in between (chi web starting at that moment) must not take it
  # from under its worker. No file-age grace: the marker decides.
  describe ".apply and a session being started" do
    def scratch_session(starting:)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp",
                                                scratch: true)
      Samagotchi::StartingMarker.mark(session.id, state_dir: tmpdir) if starting
      session.save(state_dir: tmpdir)
      session
    end

    it "keeps an unowned scratch session marked starting, and takes no count slot for it" do
      starting = scratch_session(starting: true)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(_) { false })

      expect(result[:kept]).to eq([starting.id])
      expect(File.exist?(File.join(tmpdir, "#{starting.id}.json"))).to be(true)
    end

    it "deletes one just saved once nothing is starting it and nobody owns it" do
      leftover = scratch_session(starting: false)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(_) { false })

      expect(result[:deleted]).to eq([leftover.id])
    end

    it "keeps an expired session marked starting (a resume of a two-week-old one)" do
      old = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      old.save(state_dir: tmpdir, now: Time.now - (30 * 86_400))
      Samagotchi::StartingMarker.mark(old.id, state_dir: tmpdir)

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(_) { false })

      expect(result[:kept]).to eq([old.id])
    end

    # The list is read once, then each session decided: one resumed (or
    # taken by a worker) after the first look is looked at again right
    # before its files go.
    it "looks again right before deleting, and keeps one being started or owned by then" do
      resumed, taken = Array.new(2) do
        Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
                           .tap { |s| s.save(state_dir: tmpdir, now: Time.now - (30 * 86_400)) }
      end
      owned = []
      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500,
                                     alive_check: ->(id) { owned.include?(id) },
                                     empty_check: lambda { |id|
                                       Samagotchi::StartingMarker.mark(id, state_dir: tmpdir) if id == resumed.id
                                       owned << id if id == taken.id
                                       false
                                     })

      expect(result[:deleted]).to be_empty
      expect(result[:kept]).to contain_exactly(resumed.id, taken.id)
      expect([resumed, taken].map { |s| File.exist?(File.join(tmpdir, "#{s.id}.json")) }).to eq([true, true])
    end

    # The files go under owner.lock, like a delete's, and the marker is
    # read again under it: a resume that claimed the start between the last
    # look and the lock keeps the session.
    it "removes under the owner lock, and keeps one whose start was claimed just before it" do
      gone, claimed = Array.new(2) do
        Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
                           .tap { |s| s.save(state_dir: tmpdir, now: Time.now - (30 * 86_400)) }
                           .tap { |s| FileUtils.mkdir_p(Samagotchi::Session.session_dir(s.id, state_dir: tmpdir)) }
      end
      seen = nil
      allow(Samagotchi::OwnerLock).to receive(:acquire).and_wrap_original do |original, dir, **kwargs|
        Samagotchi::StartingMarker.mark(claimed.id, state_dir: tmpdir) if dir.end_with?(claimed.id)
        original.call(dir, **kwargs).tap { seen = Samagotchi::OwnerLock.owner(dir) if dir.end_with?(gone.id) }
      end

      result = described_class.apply(state_dir: tmpdir, days: 14, max_count: 500, alive_check: ->(_) { false })

      expect(result[:deleted]).to eq([gone.id])
      expect(result[:kept]).to eq([claimed.id])
      expect(seen).to have_attributes(kind: "deleting")
      expect(File.exist?(File.join(tmpdir, "#{claimed.id}.json"))).to be(true)
    end

    it "keeps it under chi sessions clean (test_only, any_age) too" do
      starting = scratch_session(starting: true)

      result = described_class.apply(state_dir: tmpdir, days: 0, max_count: 0, test_only: true, any_age: true,
                                     alive_check: ->(_) { false })

      expect(result[:deleted]).to be_empty
      expect(result[:kept]).to eq([starting.id])
    end
  end

  describe ".prune with the default keep_status" do
    # status is turn state: a "running" left by a crashed worker protects
    # nothing; the live owner (worker or one-shot lock) is what keeps a session.
    def aged(status:, days_old: 20)
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "hi" }
      session.status = status
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      data = JSON.parse(File.read(path))
      data["updated_at"] = data["created_at"] = (Time.now - (days_old * 86_400)).iso8601(3)
      File.write(path, JSON.generate(data))
      session
    end

    def session_dir(session) = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)

    it "keeps no status by default" do
      expect(Samagotchi::Config.get("session.keep_status").to_s).to eq("")
      expect(described_class::DEFAULT_KEEP_STATUS).to eq([])
    end

    it "prunes an old session left running by a dead worker, and keeps old ones a worker or a one-shot still owns" do
      crashed = aged(status: Samagotchi::Session::STATUS_RUNNING)
      # The crashed worker's lock file is left behind, no longer held.
      Samagotchi::OwnerLock.acquire(session_dir(crashed), kind: "worker").release
      worker_running = aged(status: Samagotchi::Session::STATUS_RUNNING)
      worker_idle = aged(status: Samagotchi::Session::STATUS_IDLE)
      repl = aged(status: Samagotchi::Session::STATUS_IDLE)
      locks = [
        Samagotchi::OwnerLock.acquire(session_dir(worker_running), kind: "worker"),
        Samagotchi::OwnerLock.acquire(session_dir(worker_idle), kind: "worker"),
        Samagotchi::OwnerLock.acquire(session_dir(repl), kind: "tui")
      ]

      result = described_class.prune(state_dir: tmpdir)

      expect(result[:deleted]).to eq([crashed.id])
      expect(File.exist?(File.join(tmpdir, "#{crashed.id}.json"))).to be(false)
      expect(result[:kept]).to contain_exactly(worker_running.id, worker_idle.id, repl.id)
      [worker_running, worker_idle, repl].each do |s|
        expect(File.exist?(File.join(tmpdir, "#{s.id}.json"))).to be(true)
      end
    ensure
      locks&.each(&:release)
    end

    it "keeps an owned session past the count limit too" do
      owned = aged(status: Samagotchi::Session::STATUS_RUNNING, days_old: 1)
      newer = aged(status: Samagotchi::Session::STATUS_IDLE, days_old: 0)
      lock = Samagotchi::OwnerLock.acquire(session_dir(owned), kind: "worker")

      result = described_class.prune(state_dir: tmpdir, days: 0, max_count: 1)

      expect(result[:kept]).to contain_exactly(owned.id, newer.id)
      expect(result[:deleted]).to be_empty
    ensure
      lock&.release
    end

    # A session deleted whatever its place (scratch here) takes no --keep
    # slot: --keep 1 keeps the newest session that would otherwise stay.
    it "keeps the newest real session with --keep 1 when the newest one is a scratch session" do
      older = [4, 3, 2].map { |days| aged(status: Samagotchi::Session::STATUS_IDLE, days_old: days) }
      newest_real = aged(status: Samagotchi::Session::STATUS_IDLE, days_old: 1)
      scratch = aged(status: Samagotchi::Session::STATUS_IDLE, days_old: 0)
      path = File.join(tmpdir, "#{scratch.id}.json")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("scratch" => true)))

      result = described_class.prune(state_dir: tmpdir, days: 0, max_count: 1)

      expect(result[:kept]).to eq([newest_real.id])
      expect(result[:deleted]).to contain_exactly(scratch.id, *older.map(&:id))
      expect(File.exist?(File.join(tmpdir, "#{newest_real.id}.json"))).to be(true)
    end
  end

  # The sweep takes each session's transition lock exclusively, one try,
  # before its files go: a continue, a delete or a send holding it now
  # keeps the session for a later sweep.
  describe ".apply and a session's transition lock" do
    include TransitionHolder

    def expired
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      data = JSON.parse(File.read(path))
      data["updated_at"] = data["created_at"] = (Time.now - (20 * 86_400)).iso8601(3)
      File.write(path, JSON.generate(data))
      session
    end

    it "keeps an expired session while its lock is held (a send's shared hold too), and deletes it once free" do
      held = expired
      shared = expired
      released = Queue.new
      taken = Queue.new
      sender = Thread.new do
        Samagotchi::SessionTransition.shared(shared.id, state_dir: tmpdir) do
          taken << true
          released.pop
        end
      end
      taken.pop

      result = holding_transition(held.id, state_dir: tmpdir, kind: :delete) do
        described_class.apply(state_dir: tmpdir, days: 14, max_count: 500)
      end
      expect(result[:kept]).to include(held.id, shared.id)
      expect(result[:deleted]).to be_empty
      expect(Samagotchi::Session.exist?(held.id, state_dir: tmpdir)).to be(true)

      released << true
      sender.join
      expect(described_class.apply(state_dir: tmpdir, days: 14, max_count: 500)[:deleted]).to contain_exactly(held.id, shared.id)
    ensure
      released&.push(true)
      sender&.join
    end

    it "keeps an orphan folder whose lock is held" do
      id = SecureRandom.uuid
      dir = File.join(tmpdir, id)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "owner.lock"), "")
      age = Time.now - described_class::EMPTY_GRACE_SECONDS - 60
      File.utime(age, age, dir)

      result = holding_transition(id, state_dir: tmpdir, kind: :delete) do
        File.utime(age, age, dir) # the hold's lock file is new: the folder is still an hour old
        described_class.prune(state_dir: tmpdir)
      end
      expect(result[:deleted]).not_to include(id)
      expect(Dir.exist?(dir)).to be(true)
      File.utime(age, age, dir)
      expect(described_class.prune(state_dir: tmpdir)[:deleted]).to include(id)
    end
  end

  describe ".sweep_if_due" do
    let(:marker) { File.join(tmpdir, described_class::MARKER) }

    def old_session
      session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
      session.messages << { role: "user", content: "hi" }
      session.save(state_dir: tmpdir)
      path = File.join(tmpdir, "#{session.id}.json")
      data = JSON.parse(File.read(path))
      data["updated_at"] = (Time.now - (30 * 86_400)).iso8601(3)
      File.write(path, JSON.generate(data))
      session
    end

    it "prunes with the settings and touches its marker, then waits out the interval" do
      old = old_session

      # Through SessionManager, as the web app and hub call it.
      expect(Samagotchi::SessionManager.retention_sweep_if_due(state_dir: tmpdir)[:deleted]).to eq([old.id])
      expect(File).to exist(marker)

      again = old_session
      expect(described_class.sweep_if_due(state_dir: tmpdir)).to be_nil
      expect(Samagotchi::Session.exist?(again.id, state_dir: tmpdir)).to be(true)

      File.utime(Time.now - (25 * 3600), Time.now - (25 * 3600), marker)
      expect(described_class.sweep_if_due(state_dir: tmpdir)[:deleted]).to eq([again.id])
    end

    it "sweeps again after session.sweep_interval_hours" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.sweep_interval_hours").and_return(1)
      FileUtils.touch(marker)
      File.utime(Time.now - (2 * 3600), Time.now - (2 * 3600), marker)
      old = old_session

      expect(described_class.sweep_if_due(state_dir: tmpdir)[:deleted]).to eq([old.id])
    end

    describe "when the time since the last sweep isn't plausible" do
      def mark(seconds_ago)
        FileUtils.touch(marker)
        File.utime(Time.now - seconds_ago, Time.now - seconds_ago, marker)
      end

      def kept?(session) = Samagotchi::Session.exist?(session.id, state_dir: tmpdir)

      before { allow(Samagotchi::Log).to receive(:warn) }

      it "deletes nothing after 8 days, marks the round and logs once; the next due round sweeps" do
        old = old_session
        mark(8 * 86_400)
        allow(described_class).to receive(:sweep_strays)
        allow(described_class).to receive(:sweep_runs)

        2.times { expect(described_class.sweep_if_due(state_dir: tmpdir)).to be_nil }

        expect(kept?(old)).to be(true)
        expect(described_class).not_to have_received(:sweep_strays)
        expect(described_class).not_to have_received(:sweep_runs)
        expect(File.mtime(marker)).to be_within(60).of(Time.now)
        expect(Samagotchi::Log).to have_received(:warn).once
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:worker, "retention_postponed", hash_including(msg: include("8.0 days ago"), gap_s: be_within(60).of(8 * 86_400)))

        mark(25 * 3600)
        expect(described_class.sweep_if_due(state_dir: tmpdir)[:deleted]).to eq([old.id])
      end

      it "marks anew a last sweep far in the future, deleting nothing" do
        old = old_session
        mark(-15 * 86_400)

        expect(described_class.sweep_if_due(state_dir: tmpdir)).to be_nil

        expect(kept?(old)).to be(true)
        expect(File.mtime(marker)).to be_within(60).of(Time.now)
        expect(Samagotchi::Log).to have_received(:warn)
          .with(:worker, "retention_postponed", hash_including(msg: include("15.0 days in the future"))).once
      end

      it "waits, logging nothing, for a last sweep less than an interval in the future" do
        mark(-3600)

        expect(described_class.sweep_if_due(state_dir: tmpdir)).to be_nil

        expect(File.mtime(marker)).to be > Time.now + 3000
        expect(Samagotchi::Log).not_to have_received(:warn)
      end

      # 7 days: due a moment after the 7-day limit, so the limit alone would postpone it forever.
      { 10 => 11, 7 => 7.1 }.each do |interval_days, age_days|
        it "sweeps after #{age_days} days with an interval of #{interval_days} days" do
          allow(Samagotchi::Config).to receive(:get).and_call_original
          allow(Samagotchi::Config).to receive(:get).with("session.sweep_interval_hours").and_return(interval_days * 24)
          old = old_session
          mark(age_days * 86_400)

          expect(described_class.sweep_if_due(state_dir: tmpdir)[:deleted]).to eq([old.id])
        end
      end
    end

    it "takes the generations a rewrite replaced past the grace when the session is never saved again" do
      with_env("SAMAGOTCHI_SESSION_SPLIT_MESSAGES" => "1") do
        session = Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: "/tmp")
        session.messages << { role: "user", content: "hi" }
        session.save(state_dir: tmpdir)
        # A continue's start: two rewrites within milliseconds, each leaving
        # the generation before it a fresh stray; the link is never saved again.
        session.messages[0][:content] = "You are chi 0."
        session.save(state_dir: tmpdir)
        session.messages[0][:content] = "You are chi 1."
        session.save(state_dir: tmpdir)

        path = Samagotchi::Session.session_file(session.id, state_dir: tmpdir)
        dir = Samagotchi::Session.session_dir(session.id, state_dir: tmpdir)
        named = JSON.parse(File.read(path)).fetch("messages_log").fetch("file")
        strays = Dir.glob(File.join(dir, "messages-*.jsonl")).map { |file| File.basename(file) } - [named]
        expect(strays.size).to eq(2)
        strays.each { |name| File.utime(Time.now - 120, Time.now - 120, File.join(dir, name)) }

        described_class.sweep_if_due(state_dir: tmpdir)

        expect(Dir.glob(File.join(dir, "messages-*.jsonl")).map { |file| File.basename(file) }).to eq([named])
        expect(Samagotchi::Session.load(session.id, state_dir: tmpdir).messages.map { |message| message[:content] })
          .to eq(["You are chi 1."])
      end
    end

    it "is nil with no state dir, and when the sweep fails" do
      expect(described_class.sweep_if_due(state_dir: File.join(tmpdir, "none"))).to be_nil

      allow(Samagotchi::Session).to receive(:list).and_raise(Errno::EACCES)
      expect(described_class.sweep_if_due(state_dir: tmpdir)).to be_nil
    end
  end

  describe ".prune settings" do
    it "reads session.retention_days, session.max_count and session.keep_status when not given" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.retention_days").and_return(3)
      allow(Samagotchi::Config).to receive(:get).with("session.max_count").and_return(7)
      allow(Samagotchi::Config).to receive(:get).with("session.keep_status").and_return("running, error")
      expect(described_class).to receive(:apply)
        .with(hash_including(days: 3, max_count: 7, keep_status: %w[running error])).and_return(deleted: [], kept: [], skipped: [])

      described_class.prune(state_dir: tmpdir, keep_status: "")
    end

    it "takes the caller's values over the settings" do
      expect(described_class).to receive(:apply)
        .with(hash_including(days: 2, max_count: 4, keep_status: ["idle"])).and_return(deleted: [], kept: [], skipped: [])

      described_class.prune(state_dir: tmpdir, days: "2", max_count: 4, keep_status: "idle")
    end
  end
end
