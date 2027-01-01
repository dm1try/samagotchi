# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "spec_helper"
require "samagotchi/children_status"
require "samagotchi/context_note"
require "samagotchi/llm_context_batch"
require "samagotchi/llm_context_edit"
require "samagotchi/session_chain/carry_facts"
require "samagotchi/session_chain"
require "samagotchi/session_chain/carry_text"
require "samagotchi/session_manager"

# What chi collects of the link a continue continues, and the notes it writes
# from it (CarryFacts, CarryText), over invented sessions in a real folder.
RSpec.describe Samagotchi::SessionChain::CarryFacts do
  let(:tmp) { File.realpath(Dir.mktmpdir("carry-facts")) }
  let(:state_dir) { File.join(tmp, "sessions") }
  let(:repo) { File.join(tmp, "app") }

  before do
    FileUtils.mkdir_p(repo)
    git(tmp, "init", "-q", "-b", "main", repo)
  end

  after { FileUtils.rm_rf(tmp) }

  def git(dir, *args)
    out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=s", "-c", "user.email=s@example.com", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?
  end

  def put(path, text = "x\n")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def user(text, at: nil, **rest) = { role: "user", content: text, at: at, turn_id: "t-#{text.hash}", **rest }.compact
  def answer(text) = { role: "model", content: text }

  def call(id, name, args, output)
    [{ role: "model", content: "", tool_calls: [{ "id" => id, "name" => name, "arguments" => args }] },
     { role: "tool_response", tool_call_id: id, content: "[#{name}]\n#{output}" }]
  end

  def write(id, path) = call(id, "write", { "path" => path, "content" => "x" }, "Written #{path}")

  def session(messages, folder: repo, **fields)
    Samagotchi::Session.new_session(mode: "assist", model_name: "main:m", working_directory: folder).tap do |s|
      s.messages = messages
      fields.each { |name, value| s.public_send(:"#{name}=", value) }
      s.save(state_dir: state_dir)
    end
  end

  def dir_of(session) = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)

  # As SessionContinue.link_notes reads them.
  def facts(session, move: [], **)
    described_class.new(session, state_dir: state_dir, **,
                        delegates: -> { Samagotchi::ChildrenStatus.named(session.id, move, state_dir: state_dir) },
                        task_lives: ->(id, root) { !Samagotchi::SessionManager::RunningTasks.read_task(id, root: root).nil? })
  end

  def notes(session, **) = Samagotchi::SessionChain::CarryText.notes(facts(session, **))
  def work(session, **) = notes(session, **).first.text
  def said(session) = notes(session)[1].text

  # The conversation a link starts with after +session+ was continued into it.
  def next_link(session, messages = [])
    absorbed = notes(session).each_with_index.map do |note, index|
      Samagotchi::ContextNote.message(note_id: "#{session.id}-#{index}", text: note.text, source: Samagotchi::SessionChain::NOTE_SOURCE,
                                      carried: note.carried && JSON.parse(JSON.generate(note.carried)))
    end
    session([*absorbed, *messages])
  end

  def task(id, command: "npm test", status: "completed", exit_code: 1, folder: repo, **fields)
    log = File.join("tmp", "tasks", id, "output.log")
    put(File.join(folder, "tmp", "tasks", id, "task.json"),
        JSON.generate({ id: id, command: command, cwd: folder, status: status, exit_code: exit_code, output_path: log }.merge(fields)))
    id
  end

  def lost_note(**) = Samagotchi::TurnNote.failed("the request is too long", restored: true, steps: 92, **)

  # A rolled-back overflow: the real failure this phase is for, with
  # invented names. The lost turn worked in a new folder beside the session's.
  describe "a session whose last turn overflowed and was taken out" do
    let(:site) { File.join(tmp, "site") }
    let(:failed) do
      FileUtils.mkdir_p(site)
      git(tmp, "init", "-q", "-b", "draft", site)
      page = put(File.join(site, "index.html"))
      task("20270101120000-aaaaaaaa", command: "npm run build")
      session([user("Never push without my OK."), answer("Understood."),
               lost_note(files: [page], tasks: ["20270101120000-aaaaaaaa"])],
              last_prompt: "now build the login page", last_turn: { "outcome" => "failed", "origin" => "client" })
    end

    it "names the new folder, its open file, the task, the unanswered message and the rule" do
      first, second = notes(failed).map(&:text)

      expect(first).to include("Its last turn failed after 92 tool steps: the request is too long.",
                               "what they did stays",
                               "got no answer, word for word (it went back to them, and they may send it again):\nnow build the login page",
                               "In #{site}, branch draft:\n- index.html (new)",
                               "- 20270101120000-aaaaaaaa (ended, exit 1): npm run build · in #{repo} · log #{repo}/tmp/tasks/20270101120000-aaaaaaaa/output.log",
                               "that session's id is #{failed.id}")
      expect(second).to include("] Never push without my OK.")
      # Once: not also in the failure's sentence.
      expect(first.scan("index.html").size).to eq(1)
    end

    it "keeps the facts when the owner wrote on after the failed turn" do
      failed.messages += [user("what happened?"), answer("The turn was lost.")]
      failed.save(state_dir: state_dir)

      text = work(failed)

      expect(text).to include("1 turn failed (92 tool steps). Those steps were taken out", "- index.html (new)",
                              "20270101120000-aaaaaaaa")
      expect(text).not_to include("got no answer", "now build the login page")
    end

    it "has the facts with session.carry_last_answer off" do
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("session.carry_last_answer").and_return(false)

      first, second = notes(failed).map(&:text)

      expect(first).to include("- index.html (new)", "now build the login page")
      expect(second).not_to include("Its last answer")
    end
  end

  describe "the failed last turn" do
    it "says a second failure's reason, and the steps of the turn before it" do
      list = Samagotchi::TurnNote.replace_trailing([user("a"), lost_note(files: ["a.rb"], tasks: [])],
                                                   Samagotchi::TurnNote.failed("host is down", restored: true))

      text = work(session(list, last_prompt: "again"))

      expect(text).to include("Its last turn failed: host is down. 1 earlier turn failed too (92 tool steps). Those steps")
    end

    it "keeps the turn note's words for a turn whose work stayed" do
      note = Samagotchi::TurnNote.failed("host is down", steps: 3)

      text = work(session([user("do it"), note], last_prompt: "do it"))

      expect(text).to include("the previous turn failed after 3 tool steps: host is down. Its work so far")
      expect(text).not_to include("got no answer, word for word")
    end

    it "doesn't take another sender's message for the owner's" do
      [{ "outcome" => "failed", "origin" => "agent" }, { "outcome" => "failed", "origin" => "client", "author" => "p:sam" }].each do |turn|
        previous = session([user("a"), lost_note], last_prompt: "from someone else", last_turn: turn)
        expect(facts(previous).unanswered).to be_nil
      end
    end

    it "doesn't take a worker's crash reason for a message" do
      previous = session([user("a"), lost_note], last_prompt: "boot failed", status: "error")

      expect(facts(previous).unanswered).to be_nil
    end

    it "says nothing for a session that ended well" do
      expect(work(session([user("a"), answer("b")]))).not_to match(/failed|no answer/)
    end
  end

  describe "the files" do
    it "counts the committed ones, and never names a file that was open before" do
      put(File.join(repo, "theirs.rb"))
      done = put(File.join(repo, "done.rb"))
      git(repo, "add", "done.rb")
      git(repo, "commit", "-q", "-m", "done")
      open = put(File.join(repo, "open.rb"))

      text = work(session([user("go"), *write("t1", done), *write("t2", open)]))

      expect(text).to include("newest first:\nIn #{repo}, branch main:\n- open.rb (new)\n" \
                              "1 other file it changed is committed, or back as before. Shell commands may have changed more.")
      expect(text).not_to include("theirs.rb", "done.rb")
    end

    it "says so when all of them are committed, and nothing when there are none" do
      done = put(File.join(repo, "done.rb"))
      git(repo, "add", "done.rb")
      git(repo, "commit", "-q", "-m", "done")

      expect(work(session([user("go"), *write("t1", done)])))
        .to include("All files it wrote or edited with its file tools are committed, or back as they were.\nShell commands")
      expect(work(session([user("go")]))).not_to include("Shell commands")
    end

    it "leaves out a failed and a read-only run" do
      put(File.join(repo, "a.rb"))
      messages = [user("go"), *call("t1", "edit", { "path" => "a.rb" }, "Error: no match"), *call("t2", "read", { "path" => "a.rb" }, "x")]

      expect(facts(session(messages)).files).to eq([])
    end

    it "groups two work trees, the newest file's first, and one line for a folder that is gone" do
      put(File.join(repo, "seed"))
      git(repo, "add", ".")
      git(repo, "commit", "-q", "-m", "seed")
      tree = File.join(tmp, "app-fix")
      git(repo, "worktree", "add", "-q", "-b", "fix/login", tree)
      gone = File.join(tmp, "app-old")
      messages = [*write("t1", put(File.join(repo, "a.rb"))), *write("t2", File.join(gone, "x.rb")), *write("t3", File.join(gone, "y.rb")),
                  *write("t4", put(File.join(tree, "b.rb")))]

      expect(work(session(messages))).to include(
        "In #{tree}, branch fix/login:\n- b.rb (new)\nIn #{repo}, branch main:\n- a.rb (new)\n" \
        "- the folder #{gone} is gone, with 2 files it changed there\n"
      )
    end

    it "names forty and counts the rest" do
      messages = (1..45).flat_map { |n| write("t#{n}", put(File.join(repo, "f#{n}.rb"))) }

      previous = session(messages)
      text = work(previous)

      expect(text.scan(/^- f\d+\.rb \(new\)$/).size).to eq(40)
      expect(text).to include("- f45.rb (new)\n- f44.rb", "- f6.rb (new)\nand 5 more\n")
      # The next link still hears of all of them.
      expect(notes(previous).first.carried["files"].size).to eq(45)
    end

    it "lists them without a state, in time, when git hangs" do
      script = put(File.join(tmp, "bin", "git"), "#!/bin/sh\nsleep 30\n")
      File.chmod(0o755, script)
      previous = session([user("go"), *write("t1", put(File.join(repo, "a.rb")))])
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      text = work(previous, git: Samagotchi::SessionChain::CarryGit.new(command: [script]))

      expect(text).to include("- a.rb (git didn't answer)")
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
    end

    it "still has the other facts when the session's folder is gone" do
      previous = session([user("go"), *write("t1", put(File.join(repo, "a.rb")))])
      FileUtils.rm_rf(repo)

      first, second = notes(previous).map(&:text)

      expect(first).to include("- the folder #{repo} is gone, with 1 file it changed there")
      expect(second).to include("] go")
    end
  end

  describe "the tasks" do
    it "names the running ones first, then the ended ones nobody looked at" do
      running = task("20270101120000-11111111", command: "npm run dev", status: "running", exit_code: nil)
      unread = task("20270101120001-22222222")
      seen = task("20270101120002-33333333")
      noted = task("20270101120003-44444444")
      allow(Samagotchi::SessionManager::RunningTasks).to receive(:read_task).with(running, root: repo).and_return(:running)
      created = [running, unread, seen, noted].each_with_index.flat_map do |id, n|
        call("c#{n}", "task_create", { "command" => "x" }, "task_id: #{id}\nstatus: running")
      end
      messages = [*created, *call("w1", "task_wait", { "task_id" => seen }, "task_id: #{seen}\nstatus: completed"),
                  *call("w2", "task_get", { "task_id" => unread }, "task_id: #{unread}\nstatus: running"),
                  Samagotchi::ContextNote.message(note_id: "task-#{noted}", text: "done", source: "task 44444444")]

      text = work(session(messages))

      expect(text.index("npm run dev")).to be < text.index(unread)
      expect(text).to include("still run", "- #{running}: npm run dev", "- #{unread} (ended, exit 1): npm test")
      expect(text).not_to include(seen, noted)
    end

    it "takes a record that says running for ended when its process is gone" do
      id = task("20270101120000-11111111", status: "running", exit_code: nil, pid: nil)
      put(File.join(repo, "tmp", "tasks", id, "exit_code"), "3\n")

      expect(facts(session([lost_note(tasks: [id])])).tasks).to contain_exactly(have_attributes(running: false, state: "ended, exit 3"))
    end

    it "names twenty, cuts a command and redacts it" do
      ids = (10..35).map { |n| task("202701011200#{n}-aaaaaaaa", command: "deploy --token=hunter2hunter2 #{"x" * 300}") }

      text = work(session([lost_note(tasks: ids)]))

      expect(text.scan(/^- \d+-aaaaaaaa/).size).to eq(20)
      expect(text).to include("and 6 more (task_list)", "--token=[redacted] xxx")
      expect(text).not_to include("hunter2", "x" * 121)
    end
  end

  it "names the delegates that move along" do
    previous = session([user("go")])
    children = (1..22).map do |n|
      session([user("part")], parent_id: previous.id, delegate: true, title: "part #{n}")
    end

    text = work(previous, move: children.map(&:id))

    expect(text).to include("Delegates that are now this session's:\n- #{children.first.id} (idle): part 1 · in #{repo}", "and 2 more")
    expect(text.scan(/part \d+/).size).to eq(20)
  end

  describe "the owner's messages" do
    it "are copied word for word with their times, others' only counted" do
      at = "2027-01-01T10:02:00+01:00"
      messages = [user("fix it\n  keep the indent", at: at), answer("ok"),
                  user("from the agent", client_id: "agent:claude"), user("from a schedule", client_id: "system:schedule:1"),
                  user("from Sam", author: "p:sam", author_name: "Sam"), user("!(ls)\nx", turn_id: nil),
                  user("and the tests", kind: "input", turn_id: nil)]

      text = said(session(messages))

      time = Time.iso8601(at).localtime.strftime("%Y-%m-%d %H:%M")
      expect(text).to include("[#{time}] fix it\n  keep the indent\n\n[user] and the tests\n\n3 messages from others")
      expect(text).not_to include("from the agent", "from a schedule", "from Sam", "!(ls)")
    end

    it "keep the first three and the newest over the limit, and say what is missing" do
      messages = (1..30).map { |n| user("message #{n} #{"я" * 400}") }

      previous = session(messages)
      text = said(previous)
      shown = text.scan(/message (\d+) /).flatten.map(&:to_i)

      expect(shown.first(3)).to eq([1, 2, 3])
      expect(shown.drop(3)).to eq(((33 - shown.size + 1)..30).to_a)
      expect(text).to include("[#{30 - shown.size} messages left out here]")
      expect(text.bytesize).to be <= Samagotchi::SessionInbox::NOTE_MAX_BYTES
      expect(text).to be_valid_encoding
    end

    it "cut one that is too long and say by how much" do
      text = said(session([user("a" * 12_000), user("short")]))

      kept = text[/a{100,}/].length
      expect(text).to include("[… #{12_000 - kept} more characters left out]", "[user] short")
    end

    # A, B, C: a rule given in A is in the notes of C's start and D's.
    it "go on through every later link, with the link they came from" do
      a = session([user("Never push without my OK."), answer("ok")])
      b = next_link(a, [user("next: the header"), answer("done")])
      c = next_link(b, [user("and the footer"), answer("done")])

      expect(said(b)).to include("[link #{a.id[0, 8]}] Never push without my OK.\n\n[user] next: the header")
      expect(said(c)).to include("[link #{a.id[0, 8]}] Never push without my OK.\n\n[link #{b.id[0, 8]}] next: the header\n\n[user] and the footer")
    end

    it "go on from a link that never took its notes in" do
      a = session([user("Never push without my OK.")])
      b = session([])
      notes(a).each do |note|
        Samagotchi::SessionInbox.write_note(b.id, **note.to_h, source: Samagotchi::SessionChain::NOTE_SOURCE, state_dir: state_dir)
      end

      expect(said(b)).to include("[link #{a.id[0, 8]}] Never push without my OK.")
    end

    it "add up what was left out over the links" do
      a = session((1..30).map { |n| user("message #{n} #{"x" * 500}") })
      left = facts(a).then { |value| Samagotchi::SessionChain::CarryText.new(value).fit_messages.last }
      b = next_link(a, [user("one more #{"y" * 500}")])

      expect(left).to be_positive
      expect(said(b)).to include("[#{left + 1} messages left out here]", "message 1 ", "one more")
    end

    # A leaves some out, B adds too little to leave out more, C leaves out
    # more: one place, right after the same first three, and one total.
    it "keep one place for what is left out, and its count, over three links" do
      shown = ->(text) { text.scan(/message (\d+) |(left out here)/).map { |number, gap| gap ? :gap : number.to_i } }
      size = ->(range) { range.map { |n| user("message #{n} #{"x" * 500}") } }
      a = session(size.call(1..30))
      b = next_link(a, [user("message 31 ok")])
      c = next_link(b, size.call(32..40))

      [[a, 30], [b, 31], [c, 40]].each do |link, last|
        row = shown.call(said(link))
        left = said(link)[/\[(\d+) messages left out here\]/, 1].to_i

        expect(row.first(4)).to eq([1, 2, 3, :gap])
        expect(row.drop(4)).to eq(((last - row.size + 5)..last).to_a)
        expect(left + row.size - 1).to eq(last)
      end
    end

    it "move one of the first three that is sent again behind the place" do
      messages = (1..30).map { |n| user("message #{n} #{"x" * 500}") }
      a = session(messages)
      b = next_link(a, [messages[1]])

      order = said(b).scan(/message (\d+) |(left out here)/).map(&:compact).flatten
      expect(order.first(3)).to eq(["1", "3", "left out here"])
      expect(order.last).to eq("2")
    end

    it "hold the unanswered one for the link after the next" do
      a = session([user("a rule"), lost_note], last_prompt: "never answered")
      b = next_link(a, [user("something else")])

      expect(said(a)).not_to include("never answered")
      expect(said(b)).to include("link #{a.id[0, 8]}] never answered")
    end
  end

  it "carries a file on until it is committed, naming the link that changed it" do
    path = put(File.join(repo, "a.rb"))
    a = session([user("go"), *write("t1", path)])
    b = next_link(a, [user("go on")])
    c = next_link(b, [user("go on")])

    expect(work(c)).to include("- a.rb (new, by link #{a.id[0, 8]})")

    git(repo, "add", "a.rb")
    git(repo, "commit", "-q", "-m", "a")
    expect(work(c)).not_to include("a.rb (")
    expect(facts(next_link(c)).files).to eq([])
  end

  describe "the recap" do
    def recap(session, covered:)
      put(File.join(dir_of(session), Samagotchi::RecapStore::FILE),
          JSON.generate(text: "The recap.", created_at: "2027-01-01T10:00:00Z", covered: covered))
    end

    it "says how many turns came after it, a lost one too" do
      previous = session([user("a"), answer("b"), user("c"), lost_note])
      recap(previous, covered: 2)
      expect(said(previous)).to match(/\n\nIts recap, as of [-0-9: ]+, written before its last 2 turns:\nThe recap\.\z/)

      recap(previous, covered: 4)
      expect(said(previous)).to match(/Its recap, as of [-0-9: ]+:\nThe recap\.\z/)
    end
  end

  # An edit never changes what is saved: the note must not show the text, nor
  # point to the file that still has it.
  describe "hidden and masked text" do
    def drop(message, kind: :drop, text: nil)
      at = "2027-01-01T10:00:00Z"
      id = Samagotchi::LLMContextEdit::SELF
      edit = Samagotchi::LLMContextEdit.new(id: id, kind: kind, by: "user", note: "private", staged_at: at, applied_at: at, text: text)
      message.merge(edits: { id => edit.to_h })
    end

    it "is in neither note, nor is the file that holds it" do
      shown = session([user("my key is MARK-1"), answer("ok")])
      expect(said(shown)).to include("MARK-1")
      expect(work(shown)).to include("is saved as JSON in #{dir_of(shown)}/messages-")

      hidden = session([drop(user("my key is MARK-1")), answer("ok"), lost_note], last_prompt: "my key is MARK-1")
      expect(notes(hidden).map { |note| [note.text, note.carried] }.inspect).not_to include("MARK-1")
      expect(work(hidden)).to end_with("that session's id is #{hidden.id}.")
    end

    it "gives the words that stand in for a masked message" do
      previous = session([drop(user("my key is MARK-3"), kind: :replace, text: "my key is (masked)"), answer("ok")])

      expect(said(previous)).to include("my key is (masked)")
      expect(notes(previous).map { |note| [note.text, note.carried] }.inspect).not_to include("MARK-3")
    end

    it "doesn't go on from a carry note that was hidden itself" do
      b = next_link(session([user("MARK-2 is the rule")]))
      b.messages = b.messages.map { |message| drop(message) }
      b.save(state_dir: state_dir)

      expect(notes(b).map { |note| [note.text, note.carried] }.inspect).not_to include("MARK-2")
    end
  end

  it "redacts a secret everywhere" do
    key = "sk-ant-#{"a1" * 12}"
    previous = session([user("use #{key}"), answer("I used #{key}"), lost_note], last_prompt: "again with #{key}")

    expect(notes(previous).map { |note| [note.text, note.carried] }.inspect).not_to include(key)
  end

  describe "the limit" do
    let(:limit) { Samagotchi::SessionInbox::NOTE_MAX_BYTES }

    it "holds in bytes with everything long and Cyrillic, and every note can be written" do
      files = (1..60).map { |n| put(File.join(repo, "папка" * 8, "файл-#{n}-#{"ж" * 60}.rb")) }
      tasks = (10..39).map { |n| task("202701011200#{n}-aaaaaaaa", command: "сборка " * 60) }
      children = (1..25).map { |n| session([user("x")], title: "часть #{n} #{"ю" * 100}") }
      messages = [*(1..40).map { |n| user("сообщение #{n} #{"я" * 900}") }, answer("ответ " * 2000),
                  lost_note(files: files, tasks: tasks)]
      previous = session(messages, last_prompt: "вопрос " * 3000)
      put(File.join(dir_of(previous), Samagotchi::RecapStore::FILE), JSON.generate(text: "пересказ " * 900))

      written = notes(previous, move: children.map(&:id))

      expect(written.map { |note| note.text.bytesize }).to all(be_between(limit - 3000, limit))
      expect(written.map(&:text)).to all(be_valid_encoding)
      expect(written.first.text).to include("вопрос", "more characters left out]", "and 55 more", "and 25 more (task_list)", previous.id)
      written.each { |note| Samagotchi::SessionInbox.write_note(previous.id, **note.to_h, state_dir: state_dir) }
    end
  end

  describe "a part that fails" do
    it "is left out and logged, the others stay" do
      previous = session([user("the rule"), answer("the answer"), *write("t1", put(File.join(repo, "a.rb")))])
      allow(Samagotchi::Log).to receive(:warn)
      allow(Samagotchi::LLMContextStale).to receive(:paired_runs).and_raise(IOError, "broken")

      first, second = notes(previous).map(&:text)

      expect(first).to include("This session continues", previous.id)
      expect(second).to include("the rule")
      expect(Samagotchi::Log).to have_received(:warn)
        .with(:worker, "continue_carry_part_failed", hash_including(sid: previous.id, part: :files, error: "IOError")).once
    end
  end

  it "logs no failure for an ordinary session" do
    allow(Samagotchi::Log).to receive(:warn).and_call_original

    notes(session([user("go"), *write("t1", put(File.join(repo, "a.rb"))), answer("done")]))

    expect(Samagotchi::Log).not_to have_received(:warn)
  end
end
