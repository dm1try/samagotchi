# frozen_string_literal: true

require "fileutils"
require "json"
require "stringio"
require "tmpdir"
require "samagotchi/session_manager"
require "samagotchi/web/app"
require "support/fake_executables"
require "support/fake_provider_server"
require "support/web_server"
require_relative "../../script/phone_shortcut/command"
require_relative "../../script/phone_shortcut/simulator"

# script/phone-shortcut: the steps it writes, held to the recipe in
# docs/thin-clients.md and tried by its simulator (not Apple's Shortcuts).
RSpec.describe PhoneShortcut do
  let(:dir) { File.realpath(Dir.mktmpdir("phone-shortcut")) }
  let(:file) { PhoneShortcut::Recipe.build("chi voice") }

  after { FileUtils.rm_rf(dir) }

  def simulate(menu, said, file: self.file, address: "https://chi.example.com/ ", **)
    PhoneShortcut::Simulator.new(file, address: address, token: "made-up\n", menu: menu, answers: [said], **).run
  end

  describe PhoneShortcut::Check do
    def params(file) = file["WFWorkflowActions"].map { |action| action["WFWorkflowActionParameters"] }
    def drop(file, which, name) = file["WFWorkflowActions"].delete_at(params(file).public_send(which) { |step| step["WFVariableName"] == name })

    it "finds nothing wrong, with every option" do
      typed = PhoneShortcut::Recipe.build("desk", new_toolkit: "garden", typed: true)
      expect(described_class.new(file).problems).to eq([])
      expect(described_class.new(typed, new_toolkit: "garden").problems).to eq([])
      expect(described_class.new(typed).problems).to include(/body.*garden/)
    end

    {
      "a block never ends" => ->(s, file) { file["WFWorkflowActions"].delete_at(s.params(file).rindex { |step| step["WFControlFlowMode"] == 2 }) },
      "its answer isn't kept in answer" => ->(s, file) { s.drop(file, :index, "answer") },
      "key isn't set on every way here" => ->(s, file) { s.drop(file, :rindex, "key") },
      "the body isn't JSON" => ->(s, file) { s.params(file).find { |step| step["WFHTTPBodyType"] }["WFHTTPBodyType"] = "Form" },
      'body {"prompt"' => ->(s, file) { s.params(file).find { |step| step["WFJSONValues"] }.dig("WFJSONValues", "Value", "WFDictionaryFieldValueItems").pop },
      '"is" on a value without the type Text' => ->(s, file) { s.params(file).filter_map { |step| step.dig("WFInput", "Variable", "Value", "Aggrandizements") }.each(&:pop) },
      "an address that isn't the recipe's" => ->(s, file) { s.params(file).filter_map { |step| step["WFURL"] }.last["Value"]["string"] << "s" }
    }.each do |problem, plant|
      it "notices a planted fault: #{problem}" do
        plant.call(self, file)
        expect(described_class.new(file).problems).to include(include(problem))
      end
    end
  end

  # One can't change without the other.
  it "has the recipe's addresses, body fields, texts and numbers" do
    recipe = File.read(File.expand_path("../../docs/thin-clients.md", __dir__))[/^## iOS Shortcut recipe\n.*?(?=^## |\z)/m]
    steps = PhoneShortcut::Check.actions(file).map(&:last)
    requests = steps.select { |step| step["WFURL"] }
    addresses = requests.map { |step| PhoneShortcut::Check.plain(step["WFURL"]).delete_prefix("*") }
    fields = requests.flat_map { |step| PhoneShortcut::Check.pairs(step["WFJSONValues"]).keys }

    expect(recipe.scan(%r{`(?:GET )?<chi>(/[^`]+)`}).flatten.map { |path| path.gsub(/<[^>]+>/, "*") }.uniq).to match_array(addresses.uniq)
    expect(recipe.scan(/`(\w+)`\s=\s/).flatten.uniq - ["needs"]).to match_array(fields.uniq)
    expect(recipe[/\*\*Repeat\*\* (\d+) times/, 1]).to eq(steps.filter_map { |step| step["WFRepeatCount"] }.join)
    expect(recipe[/`error` is\s+`(\w+)` or `(\w+)`/] && [$1, $2]).to eq(PhoneShortcut::Recipe::RETRY)
    expect(recipe[/custom format\s+`(\w+)`/, 1]).to eq(steps.filter_map { |step| step["WFDateFormat"] }.uniq.join)
    expect(recipe[/Custom `(.+?)`/, 1]).to eq(steps.filter_map { |step| step["WFTextCustomSeparator"] }.join)
    expect(recipe.scan(/\*\*Replace Text\*\* `(.+?)`/).flatten).to match_array(steps.filter_map { |step| step["WFReplaceTextFind"] }.uniq - ['[\s/]+$'])
    expect(recipe).to include("**Choose from Menu** with New, Last and Pick")
    expect(steps.find { |step| step["WFMenuItems"] }["WFMenuItems"]).to contain_exactly("New", "Last", "Pick")
  end

  describe PhoneShortcut::Command do
    let(:out) { StringIO.new }
    let(:err) { StringIO.new }

    def run(*argv, shortcuts: "/nonexistent") = described_class.new(argv, out: out, err: err, shortcuts: shortcuts).run
    def fake_shortcuts(body) = FakeExecutables.fake_executable(dir, "shortcuts", body)

    it "writes the unsigned file and says so where there is no shortcuts command" do
      expect(run("build", "--name", "my <chi>", "--new-toolkit", "garden", "--typed", "--out", dir)).to eq(0)
      xml = File.read("#{dir}/my <chi>.unsigned.shortcut")
      expect(xml).to include("<string>garden</string>", "is.workflow.actions.ask<", "is.workflow.actions.showresult<")
      expect(xml).not_to include("dictatetext")
      expect(out.string).to include("checked: ", "not signed: no /nonexistent here").and(satisfy { |said| !said.include?("Next:") })
    end

    it "signs in the default mode only, and says not to share the file and what comes next" do
      expect(run("build", "--out", dir, shortcuts: fake_shortcuts("echo \"$@\" > #{dir}/args; cp \"$5\" \"$7\""))).to eq(0)
      expect(File.read("#{dir}/args")).to eq("sign --mode people-who-know-me --input #{dir}/chi voice.unsigned.shortcut --output #{dir}/chi voice.shortcut\n")
      expect(out.string.lines.last(2)).to match([/\ADon't share the signed file/, /\ANext: open it on this Mac and answer its two questions/])
    end

    it "fails with the signer's words, and leaves no older signed file" do
      File.write("#{dir}/chi voice.shortcut", "old")
      expect(run("build", "--out", dir, shortcuts: fake_shortcuts("echo not signed in to iCloud; exit 1"))).to eq(1)
      expect(err.string).to eq("signing failed: not signed in to iCloud\n")
      expect(File).not_to exist("#{dir}/chi voice.shortcut")
    end

    it "refuses what it doesn't know" do
      [[], ["run"], ["build", "--mode", "anyone"], ["build", "--name", "a/b"], ["build", "--name", ""]].each { |argv| expect(run(*argv)).to eq(2) }
      expect(Dir.children(dir)).to be_empty
    end
  end

  describe "the flow, with made-up answers" do
    def canned(*answers) = ->(_path, _real) { answers.size > 1 ? answers.shift : answers.first }

    it "sends the same request once more, then says why it was refused and stops" do
      lost = { "error" => "worker_timeout", "detail" => "No answer." }
      run = simulate("New", "hello", fault: canned(lost))
      expect(run.spoken).to eq(["No answer."])
      expect(run.sent).to match([["/api/sessions", { "prompt" => "hello", "reply_for" => "voice", "request_id" => /\A\d{17}\z/ }]] * 2)
      expect(run.sent.uniq.size).to eq(1)
      expect(simulate("New", "hello", fault: canned({ "error" => "busy", "detail" => "Busy." }))).to have_attributes(spoken: ["Busy."], sent: [anything])
    end

    it "waits ten times at most, and isn't silent when a wait fails" do
      running = { "status" => "timeout", "session_id" => "s1", "token" => "w1.x", "text" => "shop is still working." }
      run = simulate("Last", "hello", fault: canned(running))
      expect(run.sent.map(&:first).tally).to eq("/api/sessions/last/ask" => 1, "/api/sessions/s1/wait" => 10)
      failed = { "error" => "server_stopping", "detail" => "Stopping." }
      expect(simulate("Last", "hello", fault: canned(running, failed)).spoken).to eq(["shop is still working.", "chi gave no answer. Stopping."])
    end
  end

  describe "against a real chi web and workers, with a fake model" do
    let(:model) { FakeProviderServer.start }
    let(:web) { WebServer.start(Samagotchi::Web::App.new) }
    let(:file) { PhoneShortcut::Recipe.build("desk", new_toolkit: "full", typed: true) }

    around do |example|
      %w[hub shop].each { |name| FileUtils.mkdir_p(File.join(dir, name, ".git")) }
      write_chat_host(dir, model, "recap: false\nweb: {ask_dir: #{dir}/hub}\n")
      model.respond(FakeProviderServer::CHAT_PATH) do |request|
        text, *call = reply(request.json["messages"])
        { sse: FakeProviderServer.chat_events(text, tools: call.empty? ? [] : [["c1", *call]]) }
      end
      FakeProviderServer.without_webmock do
        # No test_run sessions: Pick's list and the forward's project leave those out.
        with_env(isolated_chi_env(dir, "SAMAGOTCHI_DEFAULT_MODEL" => "spec-model", "CI" => nil, "RACK_ENV" => nil, "SAMAGOTCHI_ENV" => nil)) do
          Samagotchi::Config.reload!
          Samagotchi::Log.reset!
          example.run
        end
      end
    ensure
      model.stop
      Samagotchi::Config.reload!
      Samagotchi::Log.reset!
    end

    # Before the folder goes: a worker that waits for an answer doesn't leave by itself.
    after do
      web.stop
      Samagotchi::Session.list.each { |session| Samagotchi::SessionManager.stop_session(session.id, wait: 30) }
    end

    # What the model says, or nil and the tool it calls: "lamps" goes on to the shop, which asks back.
    def reply(messages)
      said = messages.reverse.find { |message| message["role"] == "user" }["content"].to_s
      result = messages.last["content"].to_s if messages.last["role"] == "tool"
      return ["Noted."] unless said.include?("lamps")
      return result ? ["Sent."] : [nil, "forward", { project: "shop" }] unless said.include?("[Forwarded")

      result ? ["90 euros, #{result[/gross|net/i]}."] : [nil, "ask_user_question", { question: "Which price?", options: %w[gross net] }]
    end

    def ask(menu, said, **) = simulate(menu, said, address: web.url, **)

    it "asks with New, Last and Pick, and a retry runs nothing twice" do
      calls = 0
      lose_first = lambda do |_path, real|
        answer = real.call
        (calls += 1) == 1 ? { "error" => "worker_timeout" } : answer
      end
      first = ask("New", "hello", fault: lose_first)
      expect(first).to have_attributes(spoken: ["Noted."], shown: ["Noted."], answer: include("created" => false))
      id = first.answer["session_id"]
      expect(ask("Last", "more").answer).to include("status" => "done", "session_id" => id)
      listed = nil
      picked = ask("Pick", "again", choose: ->(rows) { (listed = rows).first })
      expect(picked.answer).to include("status" => "done", "session_id" => id)
      expect(listed).to match([/ • #{id[0, 4]}/])
      expect(Samagotchi::Session.load(id).messages.count { |message| message[:content] == "Noted." }).to eq(3)
    end

    it "follows a forwarded message to the question it meets, and the next message with Last answers that" do
      shop = spawn_session_for_spec(prompt: "hello", working_directory: "#{dir}/shop", model_name: "spec-model")
      eventually(timeout: 30) { expect(Samagotchi::Session.load(shop.id)).to have_attributes(status: "idle", messages: include(include(content: "Noted."))) }
      asked = ask("New", "3 lamps")
      expect(asked.spoken).to eq(["Sent to shop.", "shop asks: Which price? Choices: gross, net."])
      expect(asked.answer["status"]).to eq("waiting_for_answer")
      answered = ask("Last", "Net.")
      expect(answered.spoken).to eq(["90 euros, net."])
      expect(answered.answer["session_id"]).to eq(asked.answer["session_id"])
    end
  end
end
