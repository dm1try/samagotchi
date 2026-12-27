# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "samagotchi/testing/rspec"

# The knowledge bundle's opt-in chi sources (knowledge_add kind: chi):
# past sessions and attached context, against the real sqlite3 CLI
# (SAMAGOTCHI_SKIP_SQLITE=1 skips them where there is none). ctx.sessions
# is the kit's scripted double; which sessions it lists (this project's, no
# test_run or scratch one) is SessionStats.summaries', specified in
# spec/session_stats_spec.rb and spec/samagotchi/plugin/sessions_spec.rb.
RSpec.describe "The knowledge bundle's chi sessions and context sources", :bundle do
  before { skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1" }

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:repo) do
    File.join(sandbox.root, "acme").tap do |dir|
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "README.md"), "# Acme\n")
      Open3.capture2e("git", "-C", dir, "init", "-q", "-b", "main")
      Open3.capture2e("git", "-C", dir, "-c", "user.name=x", "-c", "user.email=x@x", "add", "-A")
      Open3.capture2e("git", "-C", dir, "-c", "user.name=x", "-c", "user.email=x@x", "commit", "-q", "-m", "init")
    end
  end
  let(:bundle) do
    load_bundle(bundle_dir, settings: { "refresh_budget_ms" => 10_000 }, host: { cwd: repo, session_id: own_id })
  end
  let(:own_id) { "aaaaaaaa-0000-4000-8000-000000000001" }
  let(:other_id) { "bbbbbbbb-0000-4000-8000-000000000002" }
  let(:third_id) { "cccccccc-0000-4000-8000-000000000003" }
  let(:unreadable) { [] }
  let(:saved) do
    {
      own_id => { title: "this one", updated_at: "2026-11-29T10:00:00.000Z",
                  messages: [{ role: "user", content: "the SSO retry, here and now" }] },
      other_id => { title: "SSO epic", updated_at: "2026-11-20T10:00:00.000Z",
                    messages: [{ role: "user", content: "Where did we leave the SSO retry?" },
                               { role: "model", content: "", thinking: "SSO hidden thought" },
                               { role: "tool_response", content: "SSO tool output" },
                               { role: "user", kind: "steer", source: "skills", content: "SSO steer" },
                               { role: "model", content: "We decided to keep the state cookie. #{"filler " * 220}" },
                               { role: "user", kind: "input", content: "and the refresh token?" },
                               { role: "model", content: "It rotates on every login." }] },
      third_id => { title: "unrelated", updated_at: "2026-11-21T10:00:00.000Z",
                    messages: [{ role: "user", content: "the build cache" }] }
    }
  end

  def script_sessions
    bundle.sessions.on(:list) do |changed_since:|
      saved.map { |id, s| { id: id, title: s[:title], updated_at: s[:updated_at], archived: false } }
           .select { |row| changed_since.nil? || Time.iso8601(row[:updated_at]) > changed_since }
    end
    bundle.sessions.on(:present_ids) { saved.keys }
    bundle.sessions.on(:read) do |id|
      raise Samagotchi::Plugin::Sessions::Error, "no session #{id}" if !saved.key?(id) || unreadable.include?(id)

      { id: id, messages: saved[id][:messages] }
    end
  end

  def search(query, **) = bundle.tool("knowledge_search", query: query, **)
  def open_at(pointer, **) = bundle.tool("knowledge_search", open: pointer, **)
  def add(location, **) = bundle.tool("knowledge_add", kind: "chi", location: location, max_age: "1h", **)
  def catalog = bundle.plugin.catalog_for(bundle.ctx, nil)

  def stale!(name)
    catalog.update { |data| data["sources"].find { |s| s["name"] == name }["refreshed_at"] = 0 }
  end

  describe "sessions" do
    before do
      script_sessions
      expect(add("sessions", why: "the epic's talk")).to match(/\Aadded chi-sessions \(chi sessions, max_age 1h\): 3 items, \d+ chunks/)
    end

    it "finds another session's user and model text, never the searching session's, tool output, thinking or steers" do
      out = search("SSO retry")
      expect(out).to match(/^1\. \[chi-sessions\] session SSO epic · 2026-11-20   → knowledge_search open: s:#{other_id}#0$/)
      expect(out).not_to include(own_id)
      %w[hidden tool steer].each { |word| expect(search("SSO #{word}")).not_to include("«#{word}»") }
      expect(search("rotates login")).to include("open: s:#{other_id}#")
    end

    it "opens a pointer: the stored text at that message, with its neighbours' pointers" do
      search("SSO retry")
      first = open_at("s:#{other_id}#0")
      expect(first.lines[1].chomp).to eq("[chi-sessions] s:#{other_id}#0 · session SSO epic · 2026-11-20")
      expect(first).to include("you: Where did we leave the SSO retry?")
      expect(first).not_to include("hidden thought")
      # The long answer (message 4) starts the next chunk, the lines after it join its rest.
      expect(first.lines.last.chomp).to eq("after: knowledge_search open: s:#{other_id}#4")
      second = open_at("knowledge_search open: s:#{other_id}#4")
      expect(second).to include("model: We decided to keep the state cookie.", "you: and the refresh token?",
                                "model: It rotates on every login.")
      expect(second).to include("before: knowledge_search open: s:#{other_id}#0")
      expect(open_at("s:#{other_id}#99")).to include("It rotates")
      expect(open_at("s:nope#1")).to start_with("Error: nothing is indexed at s:nope")
      expect(open_at("x")).to start_with("Error: open: takes a pointer")
    end

    it "reads only the sessions written since the last listing, and drops a deleted one at the next search" do
      stale!("chi-sessions")
      saved[other_id][:updated_at] = (Time.now + 60).utc.iso8601(3)
      saved[other_id][:messages] = [{ role: "user", content: "the SSO retry moved to the gateway" }]
      search("gateway")
      lists = bundle.sessions.calls_to(:list).map { |call| call.options[:changed_since] }
      expect(lists.first).to be_nil
      expect(lists.last).to be_a(Time).and(be > Time.now - 120)
      expect(bundle.sessions.calls_to(:read).map { |call| call.args.first }.last).to eq(other_id)
      expect(search("gateway")).to include("s:#{other_id}#0")

      saved.delete(other_id)
      expect(search("gateway")).to include("No results")
      expect(open_at("s:#{other_id}#0")).to start_with("Error: nothing is indexed")
    end

    it "drops a deleted session's rows at a search or an add that doesn't select the sessions source (H4)" do
      store = bundle.plugin.store_for(catalog)
      saved.delete(other_id)
      search("Acme", sources: ["project-docs"])
      expect(store.sigs("chi-sessions").keys).to contain_exactly(own_id, third_id)

      saved.delete(third_id)
      add("memories")
      expect(store.sigs("chi-sessions").keys).to eq([own_id])
    end

    it "sweeps nothing on a participant's turn" do
      store = bundle.plugin.store_for(catalog)
      saved.delete(other_id)
      bundle.set(turn_author: "p:p_0123abcd")
      search("Acme", sources: ["project-docs"])
      expect(store.sigs("chi-sessions")).to include(other_id)
    end

    it "lists in full again when the index lost the source's rows, or when it is added again" do
      FileUtils.rm_f(Dir[File.join(catalog.dir, "index.db*")])
      stale!("chi-sessions")
      expect(search("SSO retry")).to include("open: s:#{other_id}#0")
      expect(bundle.sessions.calls_to(:list).last.options[:changed_since]).to be_nil

      add("sessions")
      expect(catalog.source("chi-sessions")).to include("listed_at")
      expect(bundle.sessions.calls_to(:list).last.options[:changed_since]).to be_nil
    end

    it "opens a hit deep in a long message at its own chunk, and pages through the rest of it" do
      long = (1..120).map { |n| "Paragraph #{n} of the long answer, about nothing in particular at all here." }.join("\n")
      saved[third_id] = { title: "long", updated_at: (Time.now + 60).utc.iso8601(3),
                          messages: [{ role: "model", content: "#{long}\nThe zeppelin landed last." }] }
      stale!("chi-sessions")
      hit = search("zeppelin")
      pointer = hit[/knowledge_search open: (s:#{third_id}#0\.\d+)/, 1]
      expect(pointer).not_to be_nil
      opened = open_at(pointer)
      expect(opened).to include("zeppelin landed last")
      expect(opened).to include("before: knowledge_search open: s:#{third_id}#0")
      expect(open_at("s:#{third_id}#0")).to include("Paragraph 1 of").and(include("after: knowledge_search open: s:#{third_id}#0."))
    end

    it "never indexes a !cmd line or /continue no's reason line, chi's lines in the user's place" do
      saved[third_id] = { title: "shell", updated_at: (Time.now + 60).utc.iso8601(3),
                          messages: [{ role: "user", content: "!(env)\nZEPPELIN_HOME=/opt/zeppelin" },
                                     { role: "user", opening_id: "o-1",
                                       content: "I chose not to continue the turn that ran out of steps because: zeppelin" },
                                     { role: "user", turn_id: "t-1", content: "!(not a shell line) the zeppelin prompt" }] }
      stale!("chi-sessions")
      out = search("zeppelin")
      expect(out).to include("open: s:#{third_id}#2")
      expect(open_at("s:#{third_id}#2")).not_to include("ZEPPELIN_HOME", "chose not to continue")
      expect(search("ZEPPELIN_HOME")).to include("No results")
    end

    it "never indexes a participant's turn (their prompt, the model's answers, a line merged into it) or line" do
      saved[third_id] = {
        title: "shared", updated_at: (Time.now + 60).utc.iso8601(3),
        messages: [{ role: "user", turn_id: "t-1", content: "the owner asks about the zeppelin hangar" },
                   { role: "user", kind: "input", author: "p:p_1", author_name: "Ann", content: "zeppelin ANNLINE" },
                   { role: "model", content: "The zeppelin hangar is in Friedrichshafen." },
                   { role: "user", turn_id: "t-2", author: "p:p_1", author_name: "Ann", participant_mode: "pair",
                     content: "zeppelin ANNPROMPT" },
                   { role: "model", content: "zeppelin ANNANSWER" },
                   { role: "user", kind: "input", content: "zeppelin OWNERINPARTICIPANT" },
                   { role: "tool_response", content: "zeppelin tool" },
                   { role: "model", content: "zeppelin ANNANSWERTWO" },
                   { role: "user", turn_id: "t-3", content: "back to the zeppelin, mine again" },
                   { role: "user", kind: "input", content: "and the zeppelin mooring?" },
                   { role: "model", content: "The zeppelin mooring mast is outside." }]
      }
      stale!("chi-sessions")
      expect(search("zeppelin")).to include("open: s:#{third_id}#0")
      text = %w[0 8].map { |at| open_at("s:#{third_id}##{at}") }.join
      expect(text).to include("you: the owner asks about the zeppelin hangar", "model: The zeppelin hangar is in Friedrichshafen.",
                              "you: back to the zeppelin, mine again", "you: and the zeppelin mooring?",
                              "model: The zeppelin mooring mast is outside.")
      %w[ANNLINE ANNPROMPT ANNANSWER ANNANSWERTWO OWNERINPARTICIPANT].each do |word|
        expect(text).not_to include(word)
        expect(search(word)).to include("No results")
      end
    end

    it "never indexes the rest of a participant's running turn after a line merged into it (a live snapshot)" do
      # Bridge::TurnAccumulator.messages_of: the prompt with its turn_id, merged input with no kind.
      saved[third_id] = {
        title: "live", updated_at: (Time.now + 60).utc.iso8601(3),
        messages: [{ role: "user", turn_id: "t-1", content: "the owner's zeppelin question" },
                   { role: "model", content: "The zeppelin answer for the owner." },
                   { role: "user", turn_id: "t-2", author: "p:p_1", author_name: "Ann", content: "zeppelin ANNLIVE" },
                   { role: "user", content: "zeppelin OWNERLIVE" },
                   { role: "model", content: "zeppelin ANNLIVEANSWER" }]
      }
      stale!("chi-sessions")
      expect(search("zeppelin")).to include("open: s:#{third_id}#0")
      expect(open_at("s:#{third_id}#0")).to include("you: the owner's zeppelin question", "model: The zeppelin answer for the owner.")
      %w[ANNLIVE OWNERLIVE ANNLIVEANSWER].each { |word| expect(search(word)).to include("No results") }
    end

    it "drops an older rule's rows at any search, the source fresh or not, and lists in full next" do
      store = bundle.plugin.store_for(catalog)
      catalog.lock do
        store.put([{ source: "chi-sessions", key: third_id, title: "session unrelated", ptr: "s:#{third_id}", url: nil,
                     path: nil, updated_at: 0, sig: "old", chunks: [{ title: "t", body: "you: ANNOLD", line: 0 }] }])
      end
      lists = bundle.sessions.calls_to(:list).size
      expect(search("ANNOLD")).to include("No results")
      expect(bundle.sessions.calls_to(:list).size).to eq(lists)
      expect(store.sigs("chi-sessions")).not_to include(third_id)
      expect(catalog.source("chi-sessions")).not_to include("listed_at")
    end

    it "lists in full once, and drops a participant's text, when the index holds rows of an older rule" do
      store = bundle.plugin.store_for(catalog)
      catalog.lock do
        store.put([{ source: "chi-sessions", key: third_id, title: "session unrelated", ptr: "s:#{third_id}", url: nil,
                     path: nil, updated_at: Time.iso8601(saved[third_id][:updated_at]).to_i,
                     sig: saved[third_id][:updated_at], chunks: [{ title: "session unrelated", body: "you: ANNOLD text", line: 0 }] }])
      end
      saved[third_id][:messages] = [{ role: "user", author: "p:p_1", turn_id: "t-1", content: "ANNOLD text" }]
      stale!("chi-sessions")
      reads = bundle.sessions.calls_to(:read).size

      expect(search("ANNOLD")).to include("No results")
      expect(bundle.sessions.calls_to(:list).last.options[:changed_since]).to be_nil
      # Only the old-rule row is read again.
      expect(bundle.sessions.calls_to(:read).drop(reads).map { |call| call.args.first }).to eq([third_id])
      expect(store.sigs("chi-sessions").values).to all(start_with("2:"))
      stale!("chi-sessions")
      search("SSO")
      expect(bundle.sessions.calls_to(:list).last.options[:changed_since]).to be_a(Time)
    end

    it "keeps listing in full after an old rule's rows went, until a listing completes" do
      store = bundle.plugin.store_for(catalog)
      catalog.lock do
        store.put([{ source: "chi-sessions", key: third_id, title: "session unrelated", ptr: "s:#{third_id}", url: nil,
                     path: nil, updated_at: 0, sig: "old", chunks: [{ title: "t", body: "you: ANNOLD", line: 0 }] }])
      end
      failing = true
      bundle.sessions.on(:list) do |changed_since:|
        raise Samagotchi::Plugin::Sessions::Error, "busy" if failing

        saved.map { |id, s| { id: id, title: s[:title], updated_at: s[:updated_at], archived: false } }
             .select { |row| changed_since.nil? || Time.iso8601(row[:updated_at]) > changed_since }
      end
      stale!("chi-sessions")
      search("ANNOLD")
      expect(catalog.source("chi-sessions")).not_to include("listed_at")

      failing = false
      stale!("chi-sessions")
      expect(search("build cache")).to include("open: s:#{third_id}#0")
      expect(bundle.sessions.calls_to(:list).last.options[:changed_since]).to be_nil
      expect(catalog.source("chi-sessions")).to include("listed_at")
    end

    it "redacts secrets in a session's text and title before they are indexed" do
      key = "sk-ant-#{"a1" * 12}"
      token = "ghp_#{"B2" * 12}"
      saved[third_id] = { title: "use #{token}", updated_at: (Time.now + 60).utc.iso8601(3),
                          messages: [{ role: "user", content: "the vault key is #{key}, the deploy token #{token}" },
                                     { role: "model", content: "Stored #{key} in the vault." }] }
      stale!("chi-sessions")
      out = search("vault")
      expect(out).to include("open: s:#{third_id}#0")
      expect(out).not_to include(key, token)
      opened = open_at("s:#{third_id}#0")
      expect(opened).to include("the vault key is [redacted]", "· session use [redacted]")
      expect(opened).not_to include(key, token)
      expect(search(token)).to include("No results")
    end

    # The failing text says which call it was: a message's, or the title.
    { "a message's text" => "the zeppelin key is", "its title" => "late zeppelin" }.each do |what, failing|
      it "stores nothing of a session when ctx.redact fails on #{what}, says so, and reads it again later" do
        key = "sk-ant-#{"a1" * 12}"
        saved[third_id] = { title: "late zeppelin", updated_at: (Time.now + 60).utc.iso8601(3),
                            messages: [{ role: "user", content: "the zeppelin key is #{key}" }] }
        store = bundle.plugin.store_for(catalog)
        before = store.sigs("chi-sessions")
        broken = true
        allow(bundle.ctx).to receive(:redact).and_wrap_original do |original, text|
          raise ArgumentError, "redact broke" if broken && text.include?(failing)

          original.call(text)
        end
        stale!("chi-sessions")

        expect(search("zeppelin")).to include("No results", "redact broke")
        expect(store.sigs("chi-sessions")).to eq(before)
        expect(catalog.source("chi-sessions")).to include("last_error" => "ArgumentError: redact broke")

        broken = false
        expect(search("zeppelin")).to include("open: s:#{third_id}#0")
        expect(open_at("s:#{third_id}#0")).to include("the zeppelin key is [redacted]")
      end
    end

    it "refuses open: at a deleted session before any search sweeps its rows" do
      saved.delete(other_id)
      expect(open_at("s:#{other_id}#0")).to start_with("Error: nothing is indexed at s:#{other_id}")
      expect(bundle.plugin.store_for(catalog).sigs("chi-sessions")).to include(other_id)
    end

    it "reads a session that couldn't be read again at the next listing" do
      written = Time.now.to_i - 30
      catalog.update { |data| data["sources"].find { |s| s["name"] == "chi-sessions" }["listed_at"] = written - 30 }
      saved[third_id] = { title: "late", updated_at: Time.at(written).utc.iso8601(3),
                          messages: [{ role: "user", content: "the zeppelin landing" }] }
      unreadable << third_id
      stale!("chi-sessions")
      expect(search("zeppelin")).to include("No results")
      expect(catalog.source("chi-sessions")["listed_at"]).to eq(written)

      unreadable.clear
      stale!("chi-sessions")
      expect(search("zeppelin")).to include("open: s:#{third_id}#0")
    end

    it "is dropped on a participant's turn, and open: is refused there" do
      bundle.set(turn_author: "p:p_0123abcd")
      expect(search("SSO retry", sources: ["chi-sessions"])).to eq("Error: chi sources are not searched on a participant's turn")
      expect(open_at("s:#{other_id}#0")).to eq("Error: knowledge_search open: reads chi data, which a participant's turn doesn't")
    end

    it "logs an open: as a follow-up of the search before it" do
      search("SSO retry")
      bundle.fire(:after_tool_call, tool: "knowledge_search", call: { name: "knowledge_search", args: { "open" => "s:#{other_id}#0" } },
                                    status: "ok")
      lines = File.readlines(File.join(catalog.dir, "queries.jsonl")).map { |line| JSON.parse(line) }
      expect(lines.last).to include("tool" => "knowledge_search", "arg" => "s:#{other_id}#0")
    end
  end

  it "refreshes a named catalog's sessions only from the project it was added in" do
    script_sessions
    add("sessions", catalog: "daily-review")
    elsewhere = File.join(sandbox.root, "elsewhere").tap { |dir| FileUtils.mkdir_p(dir) }
    bundle.set(cwd: elsewhere)
    named = bundle.plugin.catalog_for(bundle.ctx, "daily-review")
    named.update { |data| data["sources"].first["refreshed_at"] = 0 }
    before = bundle.sessions.calls_to(:list).size

    expect(search("SSO retry", catalog: "daily-review")).to include("open: s:#{other_id}#0")
    expect(bundle.sessions.calls_to(:list).size).to eq(before)
  end

  it "drops a named catalog's sessions rows when the source is added again from another project" do
    script_sessions
    add("sessions", catalog: "daily-review")
    named = bundle.plugin.catalog_for(bundle.ctx, "daily-review")
    expect(bundle.plugin.store_for(named).sigs("chi-sessions")).not_to be_empty
    bundle.set(cwd: File.join(sandbox.root, "elsewhere").tap { |dir| FileUtils.mkdir_p(dir) })
    # The other project has no sessions; every id is still saved (present_ids isn't per project).
    bundle.sessions.on(:list) { |changed_since:| [] }

    expect(add("sessions", catalog: "daily-review")).to start_with("added chi-sessions (chi sessions, max_age 1h): 0 items")
    expect(bundle.plugin.store_for(named).sigs("chi-sessions")).to be_empty
  end

  describe "context" do
    let(:snapshots) do
      [{ name: "board", scope: "project", session_id: nil, hint: "https://example.com/board", revision: "r1",
         fetched_at: "2026-11-28T09:00:00Z", text: "# Board\n\nPROJ-12 the state cookie fix is in review.\n" },
       { name: "pr-7", scope: "session", session_id: other_id, hint: nil, revision: "r2",
         fetched_at: "2026-11-27T09:00:00Z", text: "PR 7 moves the state cookie to the gateway.\n" }]
    end

    before do
      allow(bundle.ctx.context).to receive(:snapshots) { snapshots }
      allow(bundle.ctx.context).to receive(:list).and_return([{ name: "board", scope: "project" }])
    end

    it "finds the latest texts, read with context_read when attached here, else open:" do
      expect(add("context")).to start_with("added chi-context (chi context, max_age 1h): 2 items, 2 chunks")
      out = search("state cookie")
      expect(out).to include("[chi-context] context board · 2026-11-28   → context_read board")
      expect(out).to include("[chi-context] context pr-7 (session bbbbbbbb) · 2026-11-27   → " \
                             "knowledge_search open: c:session:#{other_id}/pr-7#1")
      expect(open_at("c:session:#{other_id}/pr-7#1")).to include("PR 7 moves the state cookie")
      expect(search("PROJ-12")).to include("context board")
    end

    it "drops a source gone from the snapshots at its next refresh" do
      add("context")
      snapshots.pop
      stale!("chi-context")
      expect(search("gateway")).to include("No results")
    end
  end
end
