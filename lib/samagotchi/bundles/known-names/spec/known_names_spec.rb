# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "digest"
require "fileutils"
require "tmpdir"
require "yaml"

# The known-names plugin through the bundle test kit: a near miss of a
# protected name in a tool call's command or paths is rejected with the right
# spelling (or corrected, or asked about).
RSpec.describe "The known-names bundle", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:manifest) { YAML.safe_load_file(File.join(bundle_dir, "manifest.yml")) }
  # A repo named samagotchi whose git user is "J0hnni Doe" <j0hnny@example.com>
  # (before(:context) below).
  let(:repo) { @shared_repo }
  let(:settings) { { "names" => ["jonathandoe"] } }
  # What the user picks when asked; nil: no one to ask, or dismissed.
  let(:answer) { nil }
  # Loaded at the first use, so an example may change +settings+ before it.
  let(:bundle) { load_bundle(bundle_dir, settings: settings).answer(answer) }

  # The repo, made once: the examples only read it.
  before(:context) do
    base = File.realpath(Dir.mktmpdir("known-names"))
    @shared_repo = File.join(base, "samagotchi")
    Dir.mkdir(@shared_repo)
    system("git", "-C", @shared_repo, "init", "-q")
    system("git", "-C", @shared_repo, "config", "user.name", "J0hnni Doe")
    system("git", "-C", @shared_repo, "config", "user.email", "j0hnny@example.com")
  end

  after(:context) { FileUtils.rm_rf(File.dirname(@shared_repo)) }

  before do
    allow(Dir).to receive(:home).and_return("/home/johndoe")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("USER").and_return("johndoe")
  end

  # What the hook notified, with the keys it gave only.
  def notices = bundle.notices.map { |notice| notice.to_h.compact }
  def verdict_for(call) = bundle.tool_call(call, cwd: repo)
  def shell(command) = verdict_for({ name: "execute", content: command })

  it "votes before a tool call" do
    expect(bundle.hook_names(:before_tool_call)).to eq([["known-names", "plugin.rb", 50]])
  end

  caught = {
    "ls /home/johndeo" => %w[johndeo johndoe],
    "cat ~/../johndeo/x" => %w[johndeo johndoe],
    "git -C /home/johndoe/projects/samagothci status" => %w[samagothci samagotchi],
    "ssh j0hnno@host" => %w[j0hnno J0hnni],
    "ls /home/jonathndoe/work" => %w[jonathndoe jonathandoe],
    "cd ~/projects && cat /home/Johndeo/notes.txt" => %w[Johndeo johndoe],
    # A glob in another path segment: "/" splits first, the typo is still caught.
    "ls /home/johndeo/*" => %w[johndeo johndoe],
    # "~name" is that user's home: "~" splits, the name after it is checked.
    "ls ~johndeo/x" => %w[johndeo johndoe]
  }.freeze

  let_through = [
    "ls /home/johndoe", "ls ~/projects", "echo $HOME/x", "cat ~/x", "ls johnn", "ls johnnz",
    "cd samagotchi-known-names && git status", "ls /home/johndoe/projects/samagotchi", "ps aux | grep processes",
    "ssh j0hnny@host", "echo jonathandoe", "ls ~johndoe", "cat ~johndoe/projects/samagotchi/x",
    # A token with a shell glob (*?[]{}) is not checked: a glob of a known name isn't a typo.
    "ls -d johndoe*", "ls /home/johndoe?", "ls /home/johndoe/project?", "cat samagotchi[12].log",
    "ls {johndoe,other}", "rm -rf samagotchi-*", "ls -d samagotchi*"
  ].freeze

  caught.each do |command, (miss, name)|
    it "rejects: #{command}" do
      v = shell(command)
      expect(v).to be_deny
      expect(v.deny_text).to eq(
        "denied by guardrail (hook known_names, bundle known-names): \"#{miss}\" in the command is 1 edit away from the known name \"#{name}\". " \
        "The user was not asked. Retry with \"#{name}\". If \"#{miss}\" is really what you meant, say so to the user instead of retrying."
      )
      expect(notices).to eq([{ text: "rejected execute: \"#{miss}\" looks like \"#{name}\"", level: :info,
                               hook: "plugin.rb (bundle known-names)" }])
    end
  end

  let_through.each do |command|
    it "lets through: #{command}" do
      expect(shell(command)).to be_allow
      expect(notices).to be_empty
    end
  end

  it "lets through an exact protected name followed by a URL fragment" do
    expect(shell("curl https://github.com/acme/samagotchi#a")).to be_allow
    expect(notices).to be_empty
  end

  it "rejects a misspelled protected name before a URL fragment" do
    v = shell("curl https://github.com/acme/samagothci#a")
    expect(v).to be_deny
    expect(v.reason).to include('"samagothci" in the command is 1 edit away from the known name "samagotchi"')
  end

  context "with a name that has separators" do
    let(:settings) { { "names" => ["coffee_assistant"] } }

    it "lets through the name's CamelCase forms" do
      ["cat app/CoffeeAssistant.swift", "ruby -e 'CoffeeAssistant.logger'", "echo coffeeAssistant",
       "ls coffee_assistant"].each { |command| expect(shell(command)).to be_allow, command }
      expect(notices).to be_empty
    end

    it "lets through the class name in backticks" do
      expect(shell("echo `CoffeeAssistant::HttpError`")).to be_allow
    end

    it "still rejects a typo in backticks" do
      expect(shell("echo `coffee_asistant`").reason)
        .to include('"coffee_asistant" in the command is 1 edit away from the known name "coffee_assistant"')
    end

    it "lets through the class name after a shell variable prefix" do
      expect(shell("echo $CoffeeAssistant")).to be_allow
    end

    it "lets through the class name after a shell negation prefix" do
      expect(shell("echo !CoffeeAssistant")).to be_allow
    end

    it "still rejects removed or extra separators" do
      { "ls coffeeassistant" => ["coffeeassistant", "1 edit"], "cd coffee--assistant" => ["coffee--assistant", "2 edits"],
        "echo CofeeAssistant" => ["CofeeAssistant", "2 edits"] }.each do |command, (miss, edits)|
        expect(shell(command).reason).to include("\"#{miss}\" in the command is #{edits} away from the known name \"coffee_assistant\""), command
      end
    end
  end

  context 'with glued options, backslashes and separator variants' do
    let(:settings) { { 'names' => %w[johndoe coffee_assistant release_kit], 'derive' => [] } }

    [
      'ruby -rjohndoe', 'ruby -rjohndoe/x', 'ruby -Ilib -rjohndoe -e 1',
      'ruby -rcoffee_assistant/x', 'ruby -rcoffee_assistant', "ruby -Ilib -rcoffee_assistant -e 'puts 1'"
    ].each do |command|
      it "lets through -r plus an exact known name: #{command}" do
        expect(shell(command)).to be_allow, command
        expect(notices).to be_empty
      end
    end

    [
      "rg '\\bjohndoe\\b'", "rg '\\bcoffee_assistant\\b'",
      'echo johndoe\\n', 'echo johndoe\\t', 'echo coffee_assistant\\n', 'echo coffee_assistant\\t',
      'johndoe\\ x', 'coffee_assistant\\ x', '/Users/johndoe\\/x', '/Users/coffee_assistant\\/x',
      "rg 'johndoe\\.rb'", "rg 'coffee_assistant\\.rb'",
      'ls johndoe-', 'ls coffee_assistant-', 'ls /Users/johndoe/x', 'ls /Users/coffee_assistant/x',
      'rspec -release_kit', 'ls -release_kit', 'ruby -rjohndo', 'ruby -rjhondoe'
    ].each do |command|
      it "lets through a rule-like command: #{command}" do
        expect(shell(command)).to be_allow, command
        expect(notices).to be_empty
      end
    end

    it 'accepts separator-only variants' do
      ['cd coffee-assistant', 'cd coffee.assistant'].each do |command|
        expect(shell(command)).to be_allow, command
        expect(notices).to be_empty
      end
    end

    it 'still rejects other separator and spelling variants' do
      {
        'cd cofee-assistant' => ['cofee-assistant', '2 edits', 'coffee_assistant'],
        'cd coffee-asistant' => ['coffee-asistant', '2 edits', 'coffee_assistant'],
        'cd john-doe' => ['john-doe', '1 edit', 'johndoe']
      }.each do |command, (miss, edits, name)|
        expect(shell(command).reason).to include("\"#{miss}\" in the command is #{edits} away from the known name \"#{name}\""),
                                         command
      end
    end

    it 'keeps -r in rejection advice when v0.2.3 blocked the misspelling' do
      expect(shell('ruby -rcofee_assistant/x').deny_text).to include('Retry with "-rcoffee_assistant"')
    end

    it 'keeps -r in correct mode when v0.2.3 blocked the misspelling' do
      settings.merge!('mode' => 'correct')
      v = shell('ruby -rcofee_assistant/x')
      expect(v).to be_allow
      expect(v.call[:content]).to eq('ruby -rcoffee_assistant/x')
      expect(notices).to eq([{ text: 'corrected "cofee_assistant" → "coffee_assistant" in execute', level: :info,
                               hook: 'plugin.rb (bundle known-names)' }])
    end

    it 'rejects a single-dash misspelling of an r-prefixed name without doubling r' do
      settings.merge!('names' => ['release_kit'])
      v = shell('x -relese_kit')
      expect(v).to be_deny
      expect(v.deny_text).to include('"relese_kit" in the command is 1 edit away from the known name "release_kit"')
      expect(v.deny_text).to include('Retry with "release_kit"')
    end

    it 'corrects a single-dash misspelling of an r-prefixed name without doubling r' do
      settings.merge!('names' => ['release_kit'], 'mode' => 'correct')
      v = shell('x -relese_kit')
      expect(v).to be_allow
      expect(v.call[:content]).to eq('x -release_kit')
      expect(notices).to eq([{ text: 'corrected "relese_kit" → "release_kit" in execute', level: :info,
                               hook: 'plugin.rb (bundle known-names)' }])
    end

    it 'still rejects a misspelling without the option prefix' do
      expect(shell('ruby cofee_assistant/x').reason)
        .to include('"cofee_assistant" in the command is 1 edit away from the known name "coffee_assistant"')
    end

    it 'still rejects a name with all separators removed' do
      expect(shell('ls coffeeassistant').reason)
        .to include('"coffeeassistant" in the command is 1 edit away from the known name "coffee_assistant"')
    end
  end

  context "with separators at a token's edges" do
    let(:settings) { { "names" => %w[coffee_assistant build_], "derive" => [] } }

    it "lets through the name with leading or trailing separators" do
      ["ls ../ | grep coffee_assistant-", "ls .coffee_assistant", "ls coffee_assistant__", "ls build_"].each do |command|
        expect(shell(command)).to be_allow, command
      end
      expect(notices).to be_empty
    end

    it "checks the token without them" do
      { "ls coffee_assistan-" => %w[coffee_assistan coffee_assistant], "ls _cofee_assistant_" => %w[cofee_assistant coffee_assistant],
        "ls biuld_" => %w[biuld build_] }.each do |command, (miss, name)|
        expect(shell(command).reason).to include("\"#{miss}\" in the command is 1 edit away from the known name \"#{name}\""), command
      end
    end
  end

  # Numbered siblings (tickets, worktrees, versions): a token that differs
  # from a name with a digit only in its digits is not a near miss.
  context "with a repo named after a ticket" do
    let(:repo) do
      path = File.join(File.dirname(@shared_repo), "ISSUE-8926")
      system("git", "init", "-q", path, exception: true) unless File.directory?(path)
      path
    end

    it "lets through a sibling that differs only in digits" do
      expect(shell("ls ~/projects/ISSUE-8932")).to be_allow
      expect(notices).to be_empty
    end

    it "still rejects a letter typo next to the digits" do
      expect(shell("ls ~/projects/ISUE-8926").reason)
        .to include('"ISUE-8926" in the command is 1 edit away from the known name "ISSUE-8926"')
    end
  end

  # A repository with worktrees: each session's repo_root is its own checkout.
  context "in a linked worktree" do
    let(:main) { File.join(File.dirname(@shared_repo), "coffeeshop") }
    let(:repo) { File.join(File.dirname(@shared_repo), "coffeeshop-fix-a") }
    let(:settings) { {} }

    before do
      unless File.directory?(main)
        git = ->(*args) { system("git", "-C", main, *args, out: File::NULL, err: File::NULL, exception: true) }
        FileUtils.mkdir_p(main)
        git.call("init", "-q")
        git.call("-c", "user.name=Ann", "-c", "user.email=ann@example.com", "commit", "-q", "--allow-empty", "-m", "first")
        %w[a b].each { |name| git.call("worktree", "add", "-q", "-b", name, "#{main}-fix-#{name}") }
      end
    end

    it "lets through the name of another worktree that is there, from every checkout" do
      ["ls ../coffeeshop-fix-b", "git -C #{main}-fix-b/lib status", "cd ../coffeeshop-fix-b && ls ../coffeeshop-fix-a"].each do |command|
        expect(shell(command)).to be_allow, command
      end
      expect(verdict_for({ name: "execute", content: "ls", cwd: "../coffeeshop-fix-b" })).to be_allow
      expect(bundle.tool_call({ name: "execute", content: "ls coffeeshop-fix-a" }, cwd: main)).to be_allow
      expect(notices).to be_empty
    end

    it "leaves another worktree's name as written in correct mode" do
      settings["mode"] = "correct"
      shell("rm -r ../coffeeshop-fix-b/tmp")
      expect(notices).to be_empty
    end

    it "still rejects a name no worktree has, and a typo after a real one" do
      expect(shell("ls ../coffeeshop-fix-c").reason).to include('away from the known name "coffeeshop-fix-a"')
      expect(shell("diff ../coffeeshop-fix-b ../cofeeshop-fix-a").reason).to include('"cofeeshop-fix-a" in the command')
    end

    it "protects the main checkout's name too" do
      expect(shell("ls ../cofeeshop/lib").reason)
        .to include('"cofeeshop" in the command is 1 edit away from the known name "coffeeshop"')
    end

    it "asks git for the worktrees only at a near miss" do
      klass = bundle.namespace.const_get(:KnownNames)
      shell("ls ../coffeeshop") # the main checkout's name is kept from here on
      expect_any_instance_of(klass).not_to receive(:worktrees)
      expect(shell("ls ../coffeeshop-fix-a ../elsewhere")).to be_allow
    end
  end

  it "lets through a numbered sibling of a configured name" do
    settings.merge!("names" => ["build-2"])
    expect(shell("ls build-3")).to be_allow
  end

  it "still rejects a digit typo of a name without digits" do
    expect(shell("ls /home/j0hndoe").reason).to include('"j0hndoe" in the command is 1 edit away from the known name "johndoe"')
    expect(shell("ls /home/johndoe2").reason).to include('"johndoe2" in the command is 1 edit away from the known name "johndoe"')
  end

  it "scans a read's path and a write's path, not a write's content" do
    expect(verdict_for({ name: "read", content: "~/../johndeo/x" }).reason).to include('"johndeo" in the path')
    expect(verdict_for({ name: "write", path: "/home/johndeo/a.txt", content: "x" })).to be_deny
    expect(verdict_for({ name: "write", path: "a.txt", content: "johndeo wrote this" })).to be_allow
  end

  it "counts two edits for a long name" do
    v = shell("ls /home/jonathendou")
    expect(v.reason).to eq('"jonathendou" in the command is 2 edits away from the known name "jonathandoe"')
  end

  describe "settings" do
    context "ignore:" do
      let(:settings) { { "ignore" => ["j0hnni"] } }

      it "drops a name" do
        expect(shell("ssh j0hnno@host").reason).to include('known name "j0hnny"')
      end
    end

    context "min_length:" do
      let(:settings) { { "names" => ["jonathandoe"], "min_length" => 10 } }

      it "skips shorter names and tokens" do
        expect(shell("ssh j0hnno@host")).to be_allow
        expect(shell("ls /home/jonathndoe")).to be_deny
      end
    end

    context "max_distance:" do
      let(:settings) { { "max_distance" => 2 } }

      it "widens the match" do
        expect(shell("ls johnnz").reason).to include('2 edits away from the known name "J0hnni"')
      end
    end

    context "derive: []" do
      let(:settings) { { "names" => ["jonathandoe"], "derive" => [] } }

      it "protects only the configured names" do
        expect(shell("ls /home/johndeo")).to be_allow
        expect(shell("ls /home/jonathndoe")).to be_deny
      end
    end
  end

  # When the host starts from a hook or `rebase --exec`: the git name is the
  # session's repo's, not the repo the environment names.
  it "reads the git name from the session's repo, whatever repo the environment names" do
    other = File.join(File.dirname(repo), "other")
    system("git", "init", "-q", other, exception: true)
    system("git", "-C", other, "config", "user.name", "Xavier", exception: true)

    ENV["GIT_DIR"] = File.join(other, ".git") # the kit's sandbox puts ENV back
    expect(shell("ssh j0hnno@host")).to be_deny
  end

  describe "mode: correct" do
    before { settings.merge!("mode" => "correct") }

    it "replaces the near miss in the call (whole tokens, everywhere) and says so" do
      v = shell("ls /home/johndeo/a /home/johndeo-old; echo johndeox")
      expect(v).to be_allow
      expect(v.call[:content]).to eq("ls /home/johndoe/a /home/johndoe-old; echo johndeox")
      expect(notices).to eq([{ text: 'corrected "johndeo" → "johndoe" in execute', level: :info,
                               hook: "plugin.rb (bundle known-names)" }])
    end

    it "keeps the separators around a near miss it corrects" do
      expect(shell("ls johndo-").call[:content]).to eq("ls johndoe-")
    end

    it "keeps the \"~\" of a \"~name\" it corrects" do
      expect(shell("ls ~johndeo/x").call[:content]).to eq("ls ~johndoe/x")
    end

    it "corrects a path call's path and a command's cwd" do
      expect(verdict_for({ name: "edit", path: "/home/johndeo/a.txt", content: "x" }).call[:path]).to eq("/home/johndoe/a.txt")
      v = verdict_for({ name: "execute", content: "ls", cwd: "/home/johndeo" })
      expect(v.call[:cwd]).to eq("/home/johndoe")
    end

    it "leaves an edit's old and new text and a write's content as they are" do
      # The host supplies an edit with these fields.
      edit = { name: "edit", content: "", path: "/home/johndeo/a.txt", scope: nil, old_text: "johndeo", new_text: "johndeo!",
               start_line: nil, end_line: nil }
      expect(verdict_for(edit).call).to include(path: "/home/johndoe/a.txt", old_text: "johndeo", new_text: "johndeo!")
      write = { name: "write", path: "/home/johndeo/a.txt", content: "johndeo" }
      expect(verdict_for(write).call).to include(path: "/home/johndoe/a.txt", content: "johndeo")
    end
  end

  describe "mode: ask" do
    before { settings.merge!("mode" => "ask") }

    it "asks with the call and the three options" do
      shell("ls /home/johndeo")
      expect(bundle.questions.map(&:to_h)).to eq([{
        question: "execute: execute ls /home/johndeo\n\"johndeo\" looks like a misspelling of \"johndoe\".",
        options: ["Correct it and run", "Run as is", "Deny"], header: "known-names", allow_freeform: false,
        hook: "plugin.rb (bundle known-names)", effects: nil
      }])
    end

    context "when the user picks Correct it and run" do
      let(:answer) { { selected: ["Correct it and run"], freeform: nil } }

      it "runs the corrected call" do
        v = shell("ls /home/johndeo")
        expect(v).to be_allow
        expect(v.call[:content]).to eq("ls /home/johndoe")
        expect(notices.map { |n| n[:text] }).to eq(['corrected "johndeo" → "johndoe" in execute'])
      end
    end

    context "when the user picks Run as is" do
      let(:answer) { { selected: ["Run as is"], freeform: nil } }

      it "runs the call unchanged, quietly" do
        v = shell("ls /home/johndeo")
        expect(v).to be_allow
        expect(v.call[:content]).to eq("ls /home/johndeo")
        expect(notices).to be_empty
      end
    end

    context "when the user picks Deny" do
      let(:answer) { { selected: ["Deny"], freeform: nil } }

      it "rejects with the advice" do
        expect(shell("ls /home/johndeo").deny_text).to include('Retry with "johndoe".')
      end
    end

    it "rejects when there is no one to ask (non-interactive) or the question was dismissed" do
      expect(shell("ls /home/johndeo")).to be_deny
      expect(notices.map { |n| n[:text] }).to eq(['rejected execute: "johndeo" looks like "johndoe"'])
    end
  end

  it "never raises out: a failure inside becomes one warn notice and the call runs" do
    klass = bundle.namespace.const_get(:KnownNames)
    allow(klass).to receive(:distance).and_raise(RuntimeError, "boom")
    expect(shell("ls /home/johndeo")).to be_allow
    expect(notices).to eq([{ text: "known-names failed: RuntimeError: boom", level: :warn, hook: "plugin.rb (bundle known-names)" }])
  end

  describe "the distance" do
    let(:klass) { bundle.namespace.const_get(:KnownNames) }

    { %w[jdoe jdeo] => 1, %w[johndoe johndeo] => 1, %w[samagotchi samagothci] => 1, %w[johnny johnni] => 1,
      %w[jonathandoe jonathndoe] => 1, %w[jonathandoe jonathendou] => 2, %w[abc abc] => 0, %w[abc xyz] => 3,
      %w[samagotchi samagotchi-tui-steering] => 13, ["", "abc"] => 3 }.each do |(a, b), expected|
      it "#{a.inspect} ~ #{b.inspect} = #{expected}" do
        expect(klass.distance(a, b)).to eq(expected)
      end
    end
  end

  it "has a manifest whose file and plugin checksums match, and no class-file hooks" do
    manifest["files"].each do |file, sha|
      expect(sha).to eq("sha256:#{Digest::SHA256.hexdigest(File.binread(File.join(bundle_dir, file)))}")
    end
    plugin = manifest.fetch("plugin")
    expect(plugin["sha256"]).to eq("sha256:#{Digest::SHA256.hexdigest(File.binread(File.join(bundle_dir, plugin["file"])))}")
    expect(manifest).not_to have_key("hooks")
    expect(Dir.glob(File.join(bundle_dir, "hooks", "*.rb"))).to eq([])
  end
end
