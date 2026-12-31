# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "spec_helper"
require "samagotchi/pages"
require "samagotchi/pages/runner"
require "samagotchi/pages/launch"
require_relative "support/bundle_pages"

# What a page script reads of chi (Pages::Runtime, docs/pages.md): the
# schedules from this chi's own code, and the runner staying light for a
# page that never asks.
RSpec.describe Samagotchi::Pages::Runtime do
  include BundlePages

  let(:tmp) { Dir.mktmpdir("pages-runtime") }
  let(:pages) { Samagotchi::Pages }
  let(:fixture) { File.expand_path("fixtures/schedules/listing_store.json", __dir__) }
  let(:store_path) { File.join(Samagotchi::Paths.state_dir, "schedules.json") }

  around do |example|
    with_env("XDG_CONFIG_HOME" => File.join(tmp, "config"), "XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
  ensure
    FileUtils.rm_rf(tmp)
  end

  def fixture_store
    FileUtils.mkdir_p(File.dirname(store_path))
    FileUtils.cp(fixture, store_path)
  end

  describe "#schedules" do
    before do
      require "samagotchi/schedules"
      require "samagotchi/schedule_display"
      allow(Samagotchi::Config).to receive(:get).and_call_original
      allow(Samagotchi::Config).to receive(:get).with("schedule.auto_tick").and_return(false)
      allow(Samagotchi::Config).to receive(:get).with("schedule.tick_interval_minutes").and_return(5)
    end

    it "reads every schedule as the CLI's JSON says it, with the unreadable ids and the tick warning" do
      fixture_store
      list = described_class.new.schedules
      expect(list.map(&:id)).to eq(Samagotchi::Schedules.new.entries(include_disabled: true).map(&:id))
      expect(list.unreadable_ids).to eq(["e1f2a3b4", nil])
      expect(list.warning).to eq(Samagotchi::Schedules.new.tick_warning)

      heartbeat = list.find { |schedule| schedule.id == "a1b2c3d4" }
      expect(heartbeat.to_h.slice(:name, :state, :off_reason, :skips, :max_skips, :recurrence_words, :skip_window))
        .to eq(name: "Heartbeat", state: "on", off_reason: nil, skips: 2, max_skips: 12, recurrence_words: "every 1h",
               skip_window: "≈1 h at a 5 min tick")
      expect([heartbeat.next_due, heartbeat.condition])
        .to eq(["2026-11-25T13:00:00Z", { "cmd" => "$HOME/.local/bin/coord-pane gate", "by" => "cli", "set_at" => "2026-11-24T09:00:00Z" }])
      expect(heartbeat.history.map(&:status)).to eq(%w[skipped fired])
      expect(heartbeat.history.last).to eq(described_class::Run.new(at: "2026-11-25T11:00:00Z", status: "fired",
                                                                    detail: "continued as 11111111",
                                                                    session_id: "11111111-aaaa-4aaa-8aaa-000000000002"))
      expect(list.find { |schedule| schedule.id == "f6a7b8c9" }.off_reason).to eq("failures")
    end

    it "has the members the CLI's JSON names, and the JSON only chi's bookkeeping besides" do
      fixture_store
      entries = Samagotchi::Schedules.new.entries(include_disabled: true)
      cli = entries.map { |entry| Samagotchi::ScheduleDisplay.json(entry) }
      list = described_class.new.schedules
      cli.zip(list.entries).each do |json, schedule|
        described_class::SCHEDULE_MEMBERS.each do |member|
          expected = json.fetch(member.to_s)
          expected = expected.map { |row| described_class::Run.new(**row) } if member == :history
          expect(schedule.public_send(member)).to eq(expected), "#{schedule.id} #{member}"
        end
      end
      bookkeeping = %w[recurrence busy catch_up keep_links due_was firing_since firing_token pending_session_id pending_turn_id waiting_seen_at
                       disabled_notice]
      expect(cli.flat_map(&:keys).uniq - described_class::SCHEDULE_MEMBERS.map(&:to_s) - ["future_key"]).to match_array(bookkeeping)
    end

    it "gives table rows: every member but the history, string keys" do
      fixture_store
      rows = described_class.new.schedules.rows
      expect(rows.size).to eq(10)
      expect(rows.first.keys).to eq((described_class::SCHEDULE_MEMBERS - [:history]).map(&:to_s))
      builder = Samagotchi::Pages::Builder.new("t")
      builder.table(rows, columns: { "name" => "Name", "state" => "State" })
      expect(builder.data["blocks"].first["rows"].first).to eq(%w[Dentist off])
    end

    it "is empty with no schedules file" do
      list = described_class.new.schedules
      expect([list.entries, list.unreadable_ids]).to eq([[], []])
    end

    it "raises Unreadable with Schedules::Corrupt's own words for a file that isn't JSON, and changes nothing" do
      FileUtils.mkdir_p(File.dirname(store_path))
      File.write(store_path, "{not json")
      expect { described_class.new.schedules }
        .to raise_error(described_class::Unreadable, /schedules\.json is not readable JSON .*: fix or remove it before changing schedules/)
      expect(File.read(store_path)).to eq("{not json")
      expect(File.exist?(File.join(File.dirname(store_path), "schedules.lock"))).to be(false)
    end
  end

  describe "#sessions" do
    it "returns SessionStats.read's Listing as it is, and passes the project and the days (14)" do
      require "samagotchi/session_stats"
      listing = Samagotchi::SessionStats::Listing.new(project: nil, picked_by: nil, projects: [], sessions: [], days: 14,
                                                      since: "2026-11-16T12:00:00Z", sessions_capped: false, unreadable: 0)
      allow(Samagotchi::SessionStats).to receive(:read).and_return(listing)
      expect(described_class.new.sessions).to be(listing)
      expect(described_class.new.sessions(project: "/work/proj")).to be(listing)
      expect(described_class.new.sessions(project: :all, days: 90)).to be(listing)
      expect(Samagotchi::SessionStats).to have_received(:read).with(project: nil, days: Samagotchi::SessionStats::DAYS)
      expect(Samagotchi::SessionStats).to have_received(:read).with(project: "/work/proj", days: 14)
      expect(Samagotchi::SessionStats).to have_received(:read).with(project: :all, days: 90)
    end

    it "reads the sessions under the state folder (none here)" do
      listing = described_class.new.sessions
      expect([listing.project, listing.sessions, listing.unreadable]).to eq([nil, [], 0])
    end
  end

  describe "#turn_excerpts" do
    it "returns TurnExcerpts.read's Result as it is, include_text only when true" do
      require "samagotchi/turn_excerpts"
      result = Samagotchi::TurnExcerpts::Result.new(excerpts: [], left_out: 0, unpaired: 0, unreadable: 0)
      allow(Samagotchi::TurnExcerpts).to receive(:read).and_return(result)
      pairs = [%w[s1 t1]]
      expect(described_class.new.turn_excerpts(pairs)).to be(result)
      described_class.new.turn_excerpts(pairs, include_text: true)
      described_class.new.turn_excerpts(pairs, include_text: "yes")
      expect(Samagotchi::TurnExcerpts).to have_received(:read).with(pairs, include_text: false).twice
      expect(Samagotchi::TurnExcerpts).to have_received(:read).with(pairs, include_text: true).once
    end
  end

  describe "#follow_ups" do
    it "returns FollowUps.read's Result as it is, and passes the project and the days (7)" do
      require "samagotchi/follow_ups"
      result = described_class.new.follow_ups
      expect(result).to be_a(Samagotchi::FollowUps::Result).and have_attributes(pairs: [], days: 7)
      allow(Samagotchi::FollowUps).to receive(:read).and_return(result)
      expect(described_class.new.follow_ups).to be(result)
      described_class.new.follow_ups(project: :all, days: 14)
      expect(Samagotchi::FollowUps).to have_received(:read).with(project: nil, days: Samagotchi::FollowUps::DAYS)
      expect(Samagotchi::FollowUps).to have_received(:read).with(project: :all, days: 14)
    end
  end

  describe "#guard_blocks" do
    it "returns GuardBlocks.read's Result as it is, include_text only when true" do
      require "samagotchi/guard_blocks"
      result = described_class.new.guard_blocks
      expect(result).to be_a(Samagotchi::GuardBlocks::Result).and have_attributes(blocks: [], days: 14)
      allow(Samagotchi::GuardBlocks).to receive(:read).and_return(result)
      expect(described_class.new.guard_blocks(include_text: "yes")).to be(result)
      described_class.new.guard_blocks(project: :all, days: 30, include_text: true)
      expect(Samagotchi::GuardBlocks).to have_received(:read).with(project: nil, days: Samagotchi::GuardBlocks::DAYS, include_text: false)
      expect(Samagotchi::GuardBlocks).to have_received(:read).with(project: :all, days: 30, include_text: true)
    end
  end

  describe "#turns" do
    it "hands SavedTurns.read's sessions to the block and returns its Result, include_text only when true" do
      require "samagotchi/saved_turns"
      result = described_class.new.turns { nil }
      expect(result).to be_a(Samagotchi::SavedTurns::Result).and have_attributes(days: 14, unreadable: 0)
      allow(Samagotchi::SavedTurns).to receive(:read).and_yield(:session).and_return(result)
      sessions = []
      expect(described_class.new.turns(include_text: "yes") { |session| sessions << session }).to be(result)
      described_class.new.turns(project: :all, days: 30, include_text: true) { nil }
      expect(sessions).to eq([:session])
      expect(Samagotchi::SavedTurns).to have_received(:read).with(project: nil, days: Samagotchi::SavedTurns::DAYS, include_text: false)
      expect(Samagotchi::SavedTurns).to have_received(:read).with(project: :all, days: 30, include_text: true)
    end

    it "wants a block" do
      expect { described_class.new.turns }.to raise_error(ArgumentError, /do \|session\|/)
    end
  end

  describe "#launch_dir" do
    it "is CHI_PAGE_LAUNCH_DIR, else nil" do
      with_env(Samagotchi::Pages::LAUNCH_DIR_KEY => "/work/proj") { expect(described_class.new.launch_dir).to eq("/work/proj") }
      with_env(Samagotchi::Pages::LAUNCH_DIR_KEY => "") { expect(described_class.new.launch_dir).to be_nil }
      with_env(Samagotchi::Pages::LAUNCH_DIR_KEY => nil) { expect(described_class.new.launch_dir).to be_nil }
    end
  end

  describe "#settings" do
    def config(text)
      FileUtils.mkdir_p(File.join(tmp, "config", "samagotchi"))
      File.write(File.join(tmp, "config", "samagotchi", "config.yml"), text)
    end

    it "gives a bundle page only its manifest's settings: keys from config.yml, frozen" do
      install_page_bundle(settings: %w[include_text mask_names])
      config("bundles:\n  pager:\n    include_text: true\n    other: 1\n  else:\n    mask_names: true\n")
      settings = described_class.new(page: "board").settings
      expect(settings).to eq("include_text" => true)
      expect(settings).to be_frozen
    end

    it "is {} with no bundles: entry, for a bundle without settings:, for a user's page and with no page" do
      install_page_bundle(settings: %w[include_text])
      expect(described_class.new(page: "board").settings).to eq({})
      install_page_bundle(name: "plain", pages: { "plain.rb" => BundlePages::PAGE_BODY })
      config("bundles:\n  plain:\n    include_text: true\n  pager:\n    include_text: true\n")
      expect(described_class.new(page: "plain").settings).to eq({})
      FileUtils.mkdir_p(pages.scripts_dir)
      File.write(pages.user_script_path("board"), "page('Mine') { }\n")
      expect(described_class.new(page: "board").settings).to eq({})
      expect(described_class.new.settings).to eq({})
    end
  end

  describe "#data_dir" do
    it "is a bundle page's plugin data folder, the one ctx.data_dir makes, and makes nothing" do
      install_page_bundle(name: "pager")
      dir = described_class.new(page: "board").data_dir
      expect(dir).to eq(File.join(tmp, "state", "samagotchi", "plugins", "pager"))
      expect(dir).to eq(Samagotchi::Paths.plugin_data_dir("pager"))
      expect(File.exist?(dir)).to be(false)
    end

    it "is nil for a user's page and with no page" do
      install_page_bundle(name: "pager")
      FileUtils.mkdir_p(pages.scripts_dir)
      File.write(pages.user_script_path("board"), "page('Mine') { }\n")
      expect(described_class.new(page: "board").data_dir).to be_nil
      expect(described_class.new.data_dir).to be_nil
    end
  end

  # A real runner process (Runner.run, as Launch starts it): what the page's
  # own process has loaded when its script ends.
  describe "the runner's weight" do
    def run_page(name, body)
      FileUtils.mkdir_p(pages.scripts_dir)
      File.write(File.join(pages.scripts_dir, "#{name}.rb"), body)
      lib = File.expand_path("../lib", __dir__)
      boot = 'require "samagotchi/pages/runner"; exit Samagotchi::Pages::Runner.run(ARGV)'
      _out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", boot, name, chdir: tmp)
      expect(status.exitstatus).to eq(0), err
      Samagotchi::Pages::Store.read(name).blocks.first["text"]
    end

    loaded = 'ui.text $LOADED_FEATURES.grep(%r{/samagotchi/(schedules|config|pages/runtime|session_stats|turn_excerpts|follow_ups|guard_blocks|saved_turns|pages/launch)\.rb\z})' \
             '.map { |f| File.basename(f) }.sort.join(",")'

    it "loads none of the runtime, the readers, the schedules, the config or the launcher for a page that never calls runtime" do
      expect(run_page("plain", "page 'Plain' do |ui|\n  #{loaded}\nend\n")).to eq("")
    end

    it "loads them when the page calls runtime.schedules" do
      fixture_store
      text = run_page("reads", "page 'Reads' do |ui|\n  ui.text runtime.schedules.count.to_s\n  #{loaded}\nend\n")
      expect(text).to eq("10")
      expect(Samagotchi::Pages::Store.read("reads").blocks.last["text"]).to eq("config.rb,runtime.rb,schedules.rb")
    end

    it "loads no config for a user's page reading runtime.settings, runtime.launch_dir or runtime.data_dir" do
      text = run_page("own", "page 'Own' do |ui|\n  ui.text runtime.settings.inspect + runtime.launch_dir.inspect + " \
                             "runtime.data_dir.inspect\n  #{loaded}\nend\n")
      expect(text).to eq("{}nilnil")
      expect(Samagotchi::Pages::Store.read("own").blocks.last["text"]).to eq("runtime.rb")
    end

    it "hands a bundle page's runner its own page, so runtime.settings reads the bundle's keys" do
      install_page_bundle(settings: %w[include_text],
                          pages: { "board.rb" => "page 'B' do |ui|\n  ui.text runtime.settings.inspect\nend\n" })
      FileUtils.mkdir_p(File.join(tmp, "config", "samagotchi"))
      File.write(File.join(tmp, "config", "samagotchi", "config.yml"), "bundles:\n  pager:\n    include_text: true\n    other: 1\n")
      result = Samagotchi::Pages::Launch.run("board")
      expect(result).to be_ok, result.stderr
      expect(result.page.blocks.first["text"]).to eq({ "include_text" => true }.inspect)
    end

    it "loads the counts reader alone for runtime.sessions, the extractor alone for runtime.turn_excerpts" do
      text = run_page("counts", "page 'Counts' do |ui|\n  ui.text runtime.sessions.sessions.size.to_s\n  #{loaded}\nend\n")
      expect(text).to eq("0")
      expect(Samagotchi::Pages::Store.read("counts").blocks.last["text"]).to eq("config.rb,runtime.rb,session_stats.rb")
      text = run_page("calls", "page 'Calls' do |ui|\n  ui.text runtime.turn_excerpts([]).excerpts.size.to_s\n  #{loaded}\nend\n")
      expect(text).to eq("0")
      expect(Samagotchi::Pages::Store.read("calls").blocks.last["text"]).to eq("runtime.rb,turn_excerpts.rb")
    end

    it "loads the blocks' reader for runtime.guard_blocks, with the counts' window and the follow-ups' cleaning" do
      expect(run_page("guards", "page 'Guards' do |ui|\n  ui.text runtime.guard_blocks.blocks.size.to_s\n  #{loaded}\nend\n")).to eq("0")
      expect(Samagotchi::Pages::Store.read("guards").blocks.last["text"])
        .to eq("config.rb,follow_ups.rb,guard_blocks.rb,runtime.rb,saved_turns.rb,session_stats.rb")
    end

    it "loads the turns' reader for runtime.turns, with the counts' window and no other reader" do
      expect(run_page("turns", "page 'Turns' do |ui|\n  ui.text runtime.turns { nil }.unreadable.to_s\n  #{loaded}\nend\n")).to eq("0")
      expect(Samagotchi::Pages::Store.read("turns").blocks.last["text"]).to eq("config.rb,runtime.rb,saved_turns.rb,session_stats.rb")
    end
  end

  # A page's last failure is saved (output.json) and shown: an error quotes
  # what it failed on, so a page that got text of the sessions keeps none.
  describe "the failure of a page that reads text" do
    let(:key) { "sk-ant-#{"k" * 24}" }

    before do
      id = "99999999-aaaa-4aaa-8aaa-000000000001"
      dir = File.join(tmp, "state", "samagotchi", "sessions")
      FileUtils.mkdir_p(File.join(dir, id))
      at = Time.now.utc.iso8601(3)
      messages = [{ "role" => "user", "content" => "MARK #{key}", "turn_id" => "t1", "client_id" => "web:t", "at" => at },
                  { "role" => "model", "content" => "", "tool_calls" => [{ "id" => "c", "name" => "read", "arguments" => { "path" => "MARK" } }] },
                  { "role" => "tool_response", "content" => "[read]\nMARK #{key}", "tool_call_id" => "c" }, { "role" => "model", "content" => "MARK" },
                  { "role" => "user", "content" => "PART", "turn_id" => "t2", "client_id" => "participant:p", "author" => "p:p", "at" => at }]
      File.write(File.join(dir, "#{id}.json"), JSON.generate("id" => id, "mode" => "assist", "model_name" => "m", "working_directory" => "/w", "project_root" => "/w",
                                                             "created_at" => at, "updated_at" => at, "messages" => messages))
    end

    # The error of a page whose third line is +line+, from its stored file.
    def failure(line, read: "runtime.turns(project: :all, include_text: true)")
      name = "fails"
      FileUtils.mkdir_p(Samagotchi::Pages.scripts_dir)
      File.write(Samagotchi::Pages.user_script_path(name), "#{read} do |session|\n  turn, call = session.turns.first, session.turns.first.calls.first\n  #{line}\nend\n")
      result = Samagotchi::Pages::Launch.run(name)
      expect(result).not_to be_ok
      stored = File.read(File.join(Samagotchi::Pages.state_dir, name, "output.json"))
      expect([stored, result.stderr].join).not_to match(/MARK|kkkk|PART/)
      result.page.error
    end

    it "is the kind of the error and the line, whatever quotes the text" do
      { "JSON.parse(call.result)" => "JSON::ParserError", "turn.answer.freeze << 'x'" => "FrozenError", "Integer(turn.message)" => "ArgumentError",
        "case call.args; in Array then 1; end" => "NoMatchingPatternError", "raise turn.message" => "RuntimeError", "call.args.fetch(turn.message)" => "KeyError",
        "eval(turn.message + \")\")" => "SyntaxError", "page(turn.message); page(turn.message) { |ui| ui.table [], columns: [], key: turn.message }" => "Samagotchi::Pages::Refused" }.each do |line, kind|
        expect(failure(line)).to have_attributes(message: "#{kind} (its words are left out: this page read text of your sessions)", line: 3)
      end
    end

    it "is the exit's status, without its words" do
      expect(failure("$stderr = File.open(File::NULL, 'w'); abort(turn.message)").message).to eq("the script called exit 1")
    end

    it "is the same for the other reads that give text" do
      ["runtime.follow_ups(project: :all); [1].each", "runtime.guard_blocks(project: :all, include_text: true); [1].each", "runtime.turn_excerpts([]); [1].each"].each do |read|
        script = "#{read} do |n|\n  raise 'MARK'\nend\n"
        File.write(File.join(FileUtils.mkdir_p(Samagotchi::Pages.scripts_dir).first, "other.rb"), script)
        expect(Samagotchi::Pages::Launch.run("other").page.error.message).to start_with("RuntimeError (its words")
      end
    end

    it "keeps its words when the page got no text yet: a value turns refuses, or a read without include_text" do
      expect(failure("1", read: "runtime.turns(days: 0, include_text: true)").message).to include("whole number from 1 to 366")
      expect(failure("raise \"no \#{turn.inspect} \#{call.inspect}\"", read: "runtime.turns(project: :all)").message).to start_with("no #<Turn id=\"t1\"")
    end

    it "keeps the words about a param's asked value: they are the run's own" do
      FileUtils.mkdir_p(Samagotchi::Pages.scripts_dir)
      File.write(Samagotchi::Pages.user_script_path("asks"), "runtime.turns(project: :all, include_text: true) { nil }\nparam 'part', %w[1 2]\n")
      expect(Samagotchi::Pages::Launch.run("asks", params: { "part" => "9" }).page.error.message).to eq('param part is "9" (use 1 or 2)')
    end
  end
end
