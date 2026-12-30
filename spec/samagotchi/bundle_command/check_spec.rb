# frozen_string_literal: true

require "spec_helper"
require "digest"
require "fileutils"
require "stringio"
require "tmpdir"
require "samagotchi/bundle_command"
require "samagotchi/bundle_command/check"
require "samagotchi/testing"
require "samagotchi/web/roles"

# `chi bundle check`: one finding per line, the exit status, --fix, and a
# sandboxed install (nothing of the user's read for writing, nothing written).
RSpec.describe Samagotchi::BundleCommand::Check do
  FIXTURE = File.expand_path("../../fixtures/bundles/check/clean", __dir__)

  let(:tmp) { File.realpath(Dir.mktmpdir("check-spec-")) }
  let(:dir) { File.join(tmp, "check-clean") }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  before do
    FileUtils.cp_r(FIXTURE, dir)
    refresh!
  end

  after { FileUtils.rm_rf(tmp) }

  def refresh! = File.write(manifest, Samagotchi::MemoryBundle::Shas.refresh(dir).first)
  def manifest = File.join(dir, "manifest.yml")
  def edit(rel) = File.write(File.join(dir, rel), yield(File.read(File.join(dir, rel))))

  def check(*args, path: dir)
    @status = Samagotchi::BundleCommand.new(["check", *args, path].compact, stdout: out, stderr: err).run
    out.string.lines.map(&:chomp)
  end

  def findings(level = nil) = check.select { |l| level ? l.start_with?("#{level} ") : l.match?(/\A(error|warn|info) /) }

  # What `chi update` sees of the same folder: Check with installed: true.
  def installed_findings(level = :warn)
    check = Samagotchi::BundleCommand::Check.new(dir, installed: true, stdout: StringIO.new)
    check.run
    check.findings.select { |finding| finding.level == level }.map(&:to_s)
  end

  it "passes the base fixture: registered and tests info lines, exit 0" do
    expect(check).to eq([
      "info registered plugin.rb: command /greet",
      "info registered plugin.rb: hook after_tool_call (priority 100)",
      "info tests #{dir}: no tests (fix: chi bundle new NAME writes one to copy)",
      "ok: 0 errors, 0 warnings (#{dir})"
    ])
    expect(@status).to eq(0)
  end

  it "command: what chi bundle run runs, a key of it this chi doesn't know, and a script Ruby can't read (exit 1)" do
    FileUtils.mkdir_p(File.join(dir, "scripts"))
    File.write(File.join(dir, "scripts", "tool.rb"), "puts args\n")
    edit("manifest.yml") { |text| "#{text}scripts:\n  tool.rb: sha256:00\ncommand:\n  file: tool.rb\n  summary: x\n" }
    refresh!
    lines = check
    expect(lines).to include(match(%r{\Ainfo command manifest.yml:\d+: chi bundle run check-clean runs scripts/tool.rb\z}),
                             match(/\Awarn unknown-key manifest.yml:\d+: .*manifest key command.summary:/))
    expect(@status).to eq(0)

    File.write(File.join(dir, "scripts", "tool.rb"), "def x(\n")
    refresh!
    expect(check).to include(start_with("error command scripts/tool.rb: isn't Ruby this chi can read: "))
    expect(@status).to eq(1)
  end

  it "panel / privilege: an info line per declared panel (who sees it) and per privilege it names (who holds it)" do
    edit("manifest.yml") do |text|
      text.sub("name: check-clean", "name: participants") + <<~YAML
        panels:
          - name: share
            slot: session_bar
            label: participants
            title: Participants
            blocks:
              - text: who is here
          - name: rules
            slot: participant_bar
            visible_to: participants.view
            blocks:
              - text: chi acts under the owner's rules
      YAML
    end
    line = File.readlines(manifest).index { |l| l.start_with?("panels:") } + 1
    stub_const("Samagotchi::Web::Roles::BUNDLE", { participant: %w[participants.view] }.freeze)
    expect(findings(:info)).to include(
      "info panel manifest.yml:#{line}: panel share (session_bar; seen by: owner)",
      "info panel manifest.yml:#{line}: panel rules (participant_bar; seen by: owner, participant)",
      "info privilege manifest.yml:#{line}: privilege participants.view (held by: owner, participant)"
    )
    expect(@status).to eq(0)
  end

  it "manifest: an older manifest's participants block is refused in its own words (exit 1)" do
    edit("manifest.yml") do |text|
      text.sub("name: check-clean", "name: participants") + <<~YAML
        panels:
          - name: share
            slot: session_bar
            title: Participants
            blocks: [participants]
      YAML
    end
    lines = check
    expect(lines.first).to start_with("error manifest manifest.yml: ")
    expect(lines.first).to include("panels: share: the participants block is gone (participants before 0.3.0): chi update")
    expect(@status).to eq(1)
  end

  it "panel: a view: must name a private command of this bundle that needs no field" do
    edit("manifest.yml") do |text|
      text.sub("name: check-clean", "name: participants") + <<~YAML
        panels:
          - name: list
            slot: session_bar
            label: list
            view: /greet
          - name: other
            slot: session_bar
            label: other
            view: /nope
      YAML
    end
    line = File.readlines(manifest).index { |l| l.start_with?("panels:") } + 1
    fix = "(fix: chi.command \"/greet\", …, private: true, with every field optional or defaulted)"
    lines = check
    expect(lines.grep(/\Aerror /)).to eq([
      "error panel manifest.yml:#{line}: panel list: view names /greet, which isn't private (only its asker gets a " \
      "panel's answer) #{fix}",
      "error panel manifest.yml:#{line}: panel other: view names /nope, which this bundle doesn't register " \
      "#{fix.sub("/greet", "/nope")}"
    ])

    edit("plugin.rb") do |text|
      text.sub('chi.command("/greet", "greets")', 'chi.command("/greet", "greets", private: true, params: { who: { required: true } })')
    end
    refresh!
    out.truncate(0)
    out.rewind
    expect(findings(:error)).to include(
      "error panel manifest.yml:#{line}: panel list: view names /greet, which needs who (a view is asked with no values) #{fix}"
    )
  end

  it "start-command: a command the start page offers is this bundle's own and public" do
    edit("manifest.yml") { |text| "#{text}start_commands: {/greet: 'greet someone: /greet Alex', /nope: nothing}\n" }
    line = File.readlines(manifest).index { |l| l.start_with?("start_commands:") } + 1
    nope = "error start-command manifest.yml:#{line}: start_commands: /nope: this bundle doesn't register it (fix: chi.command \"/nope\", …, not private)"
    expect(check.grep(/start-command/)).to contain_exactly("info start-command manifest.yml:#{line}: /greet: greet someone: /greet Alex", nope)
    expect(@status).to eq(1)

    edit("plugin.rb") { |text| text.sub('chi.command("/greet", "greets")', 'chi.command("/greet", "greets", private: true)') }
    refresh!
    out.truncate(0)
    out.rewind
    expect(check.grep(/start-command/).first).to include("start_commands: /greet: it is private (a session's first line is public)")
  end

  def with_button(command, extra = "")
    edit("manifest.yml") do |text|
      text + <<~YAML
        message_actions:
          - name: ask
            on: answer
            label: Ask
            command: #{command} {turn}
            #{extra}
      YAML
    end
    File.readlines(manifest).index { |l| l.start_with?("message_actions:") } + 1
  end

  it "message-action: a button's command is this bundle's own, public, anytime and without params:" do
    line = with_button("/greet about")
    greet = lambda do |options|
      edit("plugin.rb") { |text| text.sub(%r{chi\.command\("/greet", "greets".*?\)}, "chi.command(\"/greet\", \"greets\"#{options})") }
      refresh!
      out.truncate(0)
      out.rewind
      check.grep(/message-action/)
    end
    refused = lambda do |why|
      ["error message-action manifest.yml:#{line}: button ask: command names /greet, #{why} " \
       "(fix: chi.command \"/greet\", …, anytime: true, with no params:)"]
    end

    expect(greet[""]).to eq(refused["which isn't anytime: true (a button works while a turn runs)"])
    expect(@status).to eq(1)
    expect(greet[", private: true"]).to eq(refused["which is private (a button's command is public)"])
    expect(greet[", anytime: true, params: {}"]).to eq(refused["which has params: (a button's command takes the text)"])
    expect(greet[", anytime: true"]).to eq(["info message-action manifest.yml:#{line}: button ask (on: answer): Ask"])
  end

  it "message-action: one of chi's own commands isn't this bundle's" do
    with_button("/model")
    expect(check.grep(/message-action/)).to contain_exactly(include("names /model, which this bundle doesn't register"))
  end

  it "message-action: an entry this chi leaves out is one error, not a warning" do
    with_button("/greet", "style: icon")
    expect(check.grep(/leaves that button out/)).to contain_exactly(start_with("error message-action manifest.yml:"))
    expect(@status).to eq(1)
  end

  it "manifest: a parse error, verbatim, and the run stops (exit 1)" do
    File.write(manifest, "name: [\n")
    lines = check
    expect(lines.first).to start_with("error manifest manifest.yml: manifest.yml is not valid YAML in #{dir}: line")
    expect(lines.size).to eq(2)
    expect(@status).to eq(1)
  end

  it "missing-file: a listed file that isn't there, at its manifest line" do
    FileUtils.rm(File.join(dir, "check_note.md"))
    expect(findings(:error)).to eq(["error missing-file manifest.yml:9: lists check_note.md, which isn't in the bundle " \
                                    "(fix: add the file or drop the entry)"])
  end

  it "hooks-retired: a manifest that lists hooks, or hooks/*.rb with no key, and the run stops there (exit 1)" do
    words = Samagotchi::BundleManifest::HooksRetired::WORDS
    fix = "(fix: hook the events from plugin.rb with chi.on, then remove hooks/ and the manifest's hooks:)"
    FileUtils.mkdir_p(File.join(dir, "hooks"))
    File.write(File.join(dir, "hooks", "watch.rb"), "class Watch; end\n")
    expect(findings).to eq(["error hooks-retired hooks/: hooks/watch.rb: #{words} #{fix}"])
    expect(@status).to eq(1)

    out.truncate(0)
    out.rewind
    edit("manifest.yml") { |text| "#{text}hooks:\n  watch.rb:\n    event: after_turn\n" }
    expect(findings).to eq(["error hooks-retired manifest.yml:13: hooks: #{words} #{fix}"])
  end

  it "unlisted: a memory, plugin or script an install leaves out; a README isn't one" do
    File.write(File.join(dir, "extra.md"), "x")
    FileUtils.mkdir_p(File.join(dir, "scripts"))
    File.write(File.join(dir, "scripts", "run.sh"), "x")
    expect(findings(:warn)).to eq([
      "warn unlisted extra.md: manifest.yml's files: doesn't list it, so an install leaves it out " \
      "(fix: list it under files:, then chi bundle check --fix)",
      "warn unlisted scripts/run.sh: manifest.yml's scripts: doesn't list it, so an install leaves it out " \
      "(fix: list it under scripts:, then chi bundle check --fix)"
    ])
  end

  it "sha: a placeholder and a stale sha are errors; --fix rewrites them, then it's clean, and --fix again is a no-op" do
    File.write(manifest, File.read(FIXTURE + "/manifest.yml"))
    edit("plugin.rb") { |text| "#{text}# edited\n" }

    expect(findings(:error)).to include(
      "error sha manifest.yml:9: a placeholder sha256 for check_note.md (fix: chi bundle check --fix)",
      "error sha manifest.yml:11: a placeholder sha256 for plugin.rb (fix: chi bundle check --fix)"
    )
    expect(findings(:info)).to include("info install manifest.yml: skipped until the placeholder shas are filled " \
                                       "(fix: chi bundle check --fix)")

    out.truncate(0)
    out.rewind
    lines = check("--fix")
    expect(lines).to include(a_string_matching(/\Afixed sha plugin.rb → sha256:\h{12}…\z/))
    expect(lines.grep(/\Aerror/)).to eq([])
    expect(@status).to eq(0)
    fixed = File.read(manifest)

    out.truncate(0)
    out.rewind
    expect(check("--fix").grep(/\Afixed/)).to eq([])
    expect(File.read(manifest)).to eq(fixed)
    expect(fixed).to start_with("# The base bundle") # the layout is kept
  end

  it "sha: a plugin with no sha line installs unchecked, an error --fix can't clear" do
    edit("manifest.yml") { |text| text.sub(/^plugin:\n  file: plugin.rb\n  sha256: sha256:\h+\n/, "plugin:\n  file: plugin.rb\n") }
    expect(findings(:error)).to eq(["error sha manifest.yml:11: plugin.rb has no sha256 line, so it installs unchecked " \
                                    "(fix: add `sha256: sha256:` under its entry, then chi bundle check --fix)"])
  end

  it "requires-chi: one this chi doesn't meet (error, the Installer's same warning left out), none for code (warn)" do
    edit("manifest.yml") { |text| text.sub('">= 0.80.0"', '">= 99.0.0"') }
    expect(findings(:error)).to eq(["error requires-chi manifest.yml:7: this chi can't load it: it requires chi >= 99.0.0 " \
                                    "(this is chi #{Samagotchi::VERSION}) (fix: chi update, or lower requires_chi)"])

    out.truncate(0)
    out.rewind
    edit("manifest.yml") { |text| text.sub(/^requires_chi: .*\n/, "") }
    expect(findings(:warn)).to eq(["warn requires-chi manifest.yml: no requires_chi for a bundle with code " \
                                   "(fix: add requires_chi: \">= #{Samagotchi::VERSION}\")"])
  end

  it "requires-chi-floor: the plugin calls an API newer than requires_chi admits" do
    edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "ctx.notify(ctx.cost.total.to_s)") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.80.0\" admits chi 0.80.0, " \
                                   "but plugin.rb uses ctx.cost, which needs chi 0.83.0 (fix: requires_chi: \">= 0.83.0\")"])
  end

  it "fail-closed: a fail-closed chi.on hook in a plugin the manifest doesn't call required" do
    edit("plugin.rb") { |text| text.sub("    chi.on(:after_tool_call)", "    chi.on(:before_tool_call, on_error: :fail_closed) { |_event| nil }\n    chi.on(:after_tool_call)") }
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', "requires_chi: \">= #{Samagotchi::VERSION}\"") }
    refresh!
    expect(findings(:warn)).to eq(["warn fail-closed plugin.rb:8: a fail-closed chi.on hook, but the manifest's plugin: has no " \
                                   "required: true: if the plugin fails to load, tool calls still run " \
                                   "(fix: add required: true under plugin: in manifest.yml)"])
    out.truncate(0)
    out.rewind
    edit("manifest.yml") { |text| text.sub("  file: plugin.rb\n", "  file: plugin.rb\n  required: true\n") }
    expect(findings(:warn)).to eq([])
  end

  it "require-relative: a plugin file that loads another with require_relative" do
    edit("plugin.rb") { |text| "# require_relative \"old\" (a comment: no warning)\nrequire_relative \"helper\"\n#{text}" }
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', "requires_chi: \">= #{Samagotchi::VERSION}\"") }
    refresh!
    expect(findings(:warn)).to eq(["warn require-relative plugin.rb:2: loads a file with require_relative: an install doesn't " \
                                   "hash it, plugin_reload's card doesn't show it, and a /reload keeps its first copy " \
                                   "(fix: list the file under plugin: parts:, which chi loads in order before the plugin file)"])
    out.truncate(0)
    out.rewind
    edit("plugin.rb") { |text| text.sub("require_relative \"helper\"\n", "") }
    expect(findings(:warn)).to eq([])
  end

  it "requires-chi-floor: a member of a ctx object newer than the object itself" do
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', 'requires_chi: ">= 0.30.0"') }
    edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "ctx.notify(ctx.sessions.children.size.to_s)") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.30.0\" admits chi 0.30.0, " \
                                   "but plugin.rb uses ctx.sessions.children, which needs chi 0.34.0 " \
                                   "(fix: requires_chi: \">= 0.34.0\")"])
  end

  it "requires-chi-floor: ctx.turn_author (0.106.0) and ctx.sessions.stop (0.34.0) have floors" do
    edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "ctx.notify(ctx.turn_author.to_s)") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.80.0\" admits chi 0.80.0, " \
                                   "but plugin.rb uses ctx.turn_author, which needs chi 0.106.0 " \
                                   "(fix: requires_chi: \">= 0.106.0\")"])

    out.truncate(0)
    out.rewind
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', 'requires_chi: ">= 0.30.0"') }
    edit("plugin.rb") { |text| text.sub("ctx.notify(ctx.turn_author.to_s)", "ctx.sessions.stop(@word)") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.30.0\" admits chi 0.30.0, " \
                                   "but plugin.rb uses ctx.sessions.stop, which needs chi 0.34.0 " \
                                   "(fix: requires_chi: \">= 0.34.0\")"])
  end

  it "unknown-key: a manifest key this chi ignores, at its line, and the run still passes" do
    edit("manifest.yml") { |text| "#{text}card_layouts: [cards]\napi_version: 3\n" }
    expect(findings(:warn).grep(/unknown-key/)).to eq([
      "warn unknown-key manifest.yml:13: this chi (#{Samagotchi::VERSION}) doesn't know the manifest key card_layouts:, " \
      "so it ignores it (fix: update chi, or remove card_layouts: if it's a typo)",
      "warn unknown-key manifest.yml:14: this chi (#{Samagotchi::VERSION}) doesn't know the manifest key api_version:, " \
      "so it ignores it (fix: update chi, or remove api_version: if it's a typo)"
    ])
    expect(@status).to eq(0)
  end

  it "requires-chi-floor: a manifest key newer than the oldest chi requires_chi admits" do
    edit("manifest.yml") { |text| "#{text}session_settings: [cap]\n" }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:13: requires_chi \">= 0.80.0\" admits chi 0.80.0, " \
                                   "but the manifest uses session_settings:, which needs chi 0.84.0 " \
                                   "(fix: requires_chi: \">= 0.84.0\")"])
  end

  it "requires-chi-floor: nothing when requires_chi already admits the key's floor" do
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', 'requires_chi: ">= 0.84.0"') + "session_settings: [cap]\n" }
    refresh!
    expect(findings(:warn)).to eq([])
  end

  it "requires-chi-floor: the shape, not just the key — a files: entry given as a mapping" do
    edit("manifest.yml") do |text|
      text.sub('requires_chi: ">= 0.80.0"', 'requires_chi: ">= 0.30.0"')
          .sub(/^  check_note\.md: (sha256:\h+)$/) do
            "  check_note.md:\n    sha256: #{$1}\n    description: \"why it's there\""
          end
    end
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:8: requires_chi \">= 0.30.0\" admits chi 0.30.0, " \
                                   "but the manifest uses a files: entry given as a mapping, which needs chi 0.34.0 " \
                                   "(fix: requires_chi: \">= 0.34.0\")"])
  end

  it "requires-chi-floor: a manifest with no requires_chi at all gets the same warning, with the floor as its fix" do
    edit("manifest.yml") { |text| text.sub(/^requires_chi: .*\n/, "") + "session_settings: [cap]\n" }
    refresh!
    expect(findings(:warn).grep(/requires-chi-floor/)).to eq([
      "warn requires-chi-floor manifest.yml:#{File.read(manifest).lines.size}: no requires_chi, but the manifest " \
      "uses session_settings:, which needs chi 0.84.0 (fix: requires_chi: \">= 0.84.0\")"
    ])
  end

  it "installed: the unknown key is still a warning, the key floor never" do
    edit("manifest.yml") { |text| "#{text}card_layouts: [cards]\nsession_settings: [cap]\n" }
    refresh!
    lines = installed_findings
    expect(lines.grep(/unknown-key/)).to eq([
      "warn unknown-key manifest.yml:13: this chi (#{Samagotchi::VERSION}) doesn't know the manifest key card_layouts:, " \
      "so it ignores it (fix: update chi, or remove card_layouts: if it's a typo)"
    ])
    expect(lines.grep(/requires-chi-floor/)).to eq([])
  end

  it "settings: warns on a --set the manifest's settings: rules out, as config.yml's bundles: does" do
    edit("manifest.yml") { |text| "#{text}settings: [word]\n" }
    expect(check("--set", "wrod=hi").grep(/ settings /)).to eq([
      "warn settings manifest.yml:#{File.readlines(manifest).size}: config.yml bundles: check-clean.wrod: check-clean takes word (did you mean word?)"
    ])
    expect(@status).to eq(0)
  end

  describe "api: a call or keyword the plugin API lacks" do
    def body(code)
      edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", code) }
      refresh!
    end

    def api_findings = findings.select { |line| line.include?(" api ") }

    it "warns on ctx.*, a member's member and a keyword, each at its line, and still exits 0" do
      body("ctx.settingz\n      ctx.sessions.nope\n      ctx.card(titel: \"x\")\n      ctx.secrets.fetch(\"x\")")
      expect(api_findings).to eq([
        "warn api plugin.rb:7: ctx.settingz isn't in chi #{Samagotchi::VERSION}'s plugin API (fix: did you mean ctx.settings? docs/plugins.md has the API)",
        "warn api plugin.rb:8: ctx.sessions.nope isn't in chi #{Samagotchi::VERSION}'s plugin API (fix: docs/plugins.md has the API)",
        "warn api plugin.rb:9: ctx.card takes no titel: in chi #{Samagotchi::VERSION} (fix: did you mean title:? it takes title:, body:, actions:, level:, id:, between_turns:, rows:)",
        "warn api plugin.rb:10: ctx.secrets.fetch isn't in chi #{Samagotchi::VERSION}'s plugin API (fix: docs/plugins.md has the API)"
      ])
      expect(@status).to eq(0)
    end

    it "warns on chi.* at the line it is called, on a call that never runs" do
      edit("plugin.rb") { |text| text.sub("chi.on(", "chi.unknown_decl(\"x\") if false\n    chi.on(") }
      refresh!
      expect(api_findings.map { |line| line[/\Awarn api plugin.rb:\d+: \S+/] }).to eq(["warn api plugin.rb:8: chi.unknown_decl"])
    end

    it "takes the API's whole surface: members, values, predicates, Object's methods and keywords it declares" do
      body(<<~RUBY)
        ctx.scratch?
        ctx.log.info(:x, a: 1)
        ctx.cost.known?
        ctx.usage.turns
        ctx.sessions.send("id", "text", delivery: :queue)
        ctx.context.attach(url: "u", name: "n")
        ctx.judgments.label("r", "v", by: "me")
        ctx.http.get("u", timeout: 3)
        ctx.secrets.update("linear", timeout: 5) { |old| old }
        ctx.notify("x", level: :warn)
        ctx.steer(text: "a hash, a method with no keywords takes as its argument")
        ctx.class
        ctx&.model
        chi.ctx.settings
        chi.tool("t", "d", any: "tool forwards its keywords") { nil } if false
      RUBY
      expect(api_findings).to eq([])
    end

    it "leaves a call the plugin guards with respond_to? (a newer chi's), and one through a variable" do
      body(<<~RUBY)
        ctx.from_a_newer_chi if ctx.respond_to?(:from_a_newer_chi)
        sessions = ctx.sessions
        sessions.nope
      RUBY
      expect(api_findings).to eq([])
    end

    it "leaves a local named ctx or chi that holds something else, and takes chi.ctx's" do
      body(<<~RUBY)
        chi = Object.new
        chi.anything
      RUBY
      expect(api_findings).to eq([])

      out.truncate(0)
      out.rewind
      edit("plugin.rb") { |text| text.sub("chi = Object.new\n", "").sub("chi.anything", "ctx = chi.ctx\n        ctx.nope") }
      refresh!
      expect(api_findings.map { |line| line[/ctx\.\w+/] }).to eq(["ctx.nope"])
    end

    it "says nothing about a plugin that doesn't parse: the install's error has it" do
      edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "ctx.nope(") }
      refresh!
      expect(api_findings).to eq([])
      expect(@status).to eq(1)
    end

    it "flags the review session names this chi removed (ctx.review?, ctx.sessions.review)" do
      code = "class P; def register(chi); chi.command(\"/x\", \"d\") { |_a, ctx| ctx.review?; ctx.sessions.review }; end; end"
      expect(Samagotchi::BundleCommand::ApiCalls.new(code).findings.map(&:message))
        .to eq(["ctx.review? isn't in chi #{Samagotchi::VERSION}'s plugin API",
                "ctx.sessions.review isn't in chi #{Samagotchi::VERSION}'s plugin API"])
    end

    it "flags a call or a keyword the chips, panels, panes, conversation and grants don't have" do
      code = "class P; def register(chi); chi.command(\"/x\", \"d\") { |_a, ctx| ctx.chips.add; ctx.panels.set(\"p\", name: 1); " \
             "ctx.panes.close; ctx.conversation.edit([], why: 1); ctx.grants.invite(name: \"A\", role: 1) }; end; end"
      version = Samagotchi::VERSION
      expect(Samagotchi::BundleCommand::ApiCalls.new(code).findings.map(&:message))
        .to eq(["ctx.chips.add isn't in chi #{version}'s plugin API", "ctx.panels.set takes no name: in chi #{version}",
                "ctx.panes.close isn't in chi #{version}'s plugin API", "ctx.conversation.edit takes no why: in chi #{version}",
                "ctx.grants.invite takes no role: in chi #{version}"])
    end

    it "keeps every shipped plugin free of findings" do
      # Every file of each shipped plugin (its parts too: BundleManifest#plugin_files).
      files = Dir[File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "*", "manifest.yml")].flat_map do |path|
        dir = File.dirname(path)
        Samagotchi::BundleManifest.read(dir: dir).plugin_files.map { |file, _| File.join(dir, file) }
      end
      expect(files.map { |file| File.basename(File.dirname(file)) }).to include("mcp")
      files.each do |file|
        expect(Samagotchi::BundleCommand::ApiCalls.new(File.read(file)).findings).to eq([]), file
      end
    end
  end

  it "requires-chi-floor: what 0.140.0 and 0.141.0 added to ctx and ctx.context, a keyword too" do
    { "ctx.context.propose(title: \"t\")" => %w[ctx.context.propose 0.140.0],
      "ctx.context.candidates" => %w[ctx.context.candidates 0.140.0],
      "ctx.context.withdraw(\"n\")" => %w[ctx.context.withdraw 0.140.0],
      "ctx.continues" => %w[ctx.continues 0.141.0],
      "ctx.context.left_behind" => %w[ctx.context.left_behind 0.141.0],
      "ctx.context.attach(url: \"u\", movable: true)" => ["ctx.context.attach(movable:)", "0.141.0"] }.each do |code, (call, version)|
      out.truncate(0)
      out.rewind
      edit("plugin.rb") { |text| text.sub(/\|_args, ctx\| .*? \}/, "|_args, ctx| #{code} }") }
      refresh!
      expect(findings(:warn).grep(/requires-chi-floor/)).to eq(
        ["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.80.0\" admits chi 0.80.0, " \
         "but plugin.rb uses #{call}, which needs chi #{version} (fix: requires_chi: \">= #{version}\")"]
      )
    end
  end

  it "requires-chi-floor: a keyword added later (chi.toolkit's prompt: and groups:), with or without parens" do
    edit("manifest.yml") { |text| text.sub('requires_chi: ">= 0.80.0"', 'requires_chi: ">= 0.66.0"') }
    edit("plugin.rb") { |text| text.sub("chi.on(", "chi.toolkit \"web\", base: \"lean\",\n                prompt: \"Be brief\"\n    chi.on(") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.66.0\" admits chi 0.66.0, " \
                                   "but plugin.rb uses chi.toolkit(prompt:), which needs chi 0.72.0 " \
                                   "(fix: requires_chi: \">= 0.72.0\")"])

    out.truncate(0)
    out.rewind
    edit("plugin.rb") { |text| text.sub("prompt: \"Be brief\"", "groups: %w[chrome]") }
    refresh!
    expect(findings(:warn)).to eq(["warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.66.0\" admits chi 0.66.0, " \
                                   "but plugin.rb uses chi.toolkit(groups:), which needs chi 0.121.0 " \
                                   "(fix: requires_chi: \">= 0.121.0\")"])
  end

  describe "a page script (pages:)" do
    def with_page(body, requires: Samagotchi::VERSION, plugin: true)
      FileUtils.mkdir_p(File.join(dir, "scripts"))
      File.write(File.join(dir, "scripts", "board.rb"), body)
      edit("manifest.yml") do |text|
        text = text.sub(/^plugin:\n.*\n.*\n/, "") unless plugin
        text = text.sub('">= 0.80.0"', "\">= #{requires}\"")
        "#{text}scripts:\n  board.rb: sha256:\npages: [board.rb]\n"
      end
      FileUtils.rm_f(File.join(dir, "plugin.rb")) unless plugin
      refresh!
    end

    it "api: a call or a keyword the page API lacks, at its line, exit 0; for an installed bundle too" do
      with_page("page 'X' do |ui|\n  ui.tabel []\n  ui.table [], column: {}\nend\n")
      warnings = [
        "warn api scripts/board.rb:2: ui.tabel isn't in chi #{Samagotchi::VERSION}'s page API " \
        "(fix: did you mean ui.table? docs/pages.md has the API)",
        "warn api scripts/board.rb:3: ui.table takes no column: in chi #{Samagotchi::VERSION} " \
        "(fix: did you mean columns:? it takes columns:, format:, key:, total:)"
      ]
      expect(findings(:warn)).to eq(warnings)
      expect(@status).to eq(0)
      expect(installed_findings).to eq(warnings)
    end

    it "requires-chi-floor: the newest call, with a plugin and without one; never for an installed bundle" do
      [true, false].each do |plugin|
        FileUtils.rm_rf(dir)
        FileUtils.cp_r(FIXTURE, dir)
        out.truncate(0)
        out.rewind
        with_page("page('X') { |ui| ui.text runtime.sessions(days: 7).days.to_s }\n", requires: "0.195.0", plugin: plugin)
        expect(findings(:warn)).to eq([
          "warn requires-chi-floor manifest.yml:7: requires_chi \">= 0.195.0\" admits chi 0.195.0, but scripts/board.rb uses " \
          "runtime.sessions(days:), which needs chi 0.222.0 (fix: requires_chi: \">= 0.222.0\")"
        ])
        expect(installed_findings).to eq([])
      end
    end

    it "requires-chi-floor: the plugin's call when that is the newer one" do
      edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "ctx.notify(ctx.found.to_s)") }
      with_page("page('X') { |ui| ui.text runtime.launch_dir.to_s }\n", requires: "0.189.0")
      expect(findings(:warn)).to include(/but plugin\.rb uses ctx\.found, which needs chi 0\.213\.0/).and have_attributes(size: 1)
    end

    it "page: a script Ruby can't read is an error (exit 1), for an installed bundle too" do
      with_page("page 'X' do |ui|\n  ui.text(\nend\n")
      expect(findings(:error)).to match([%r{\Aerror page scripts/board\.rb: isn't Ruby this chi can read: \S}])
      expect(@status).to eq(1)
      expect(installed_findings(:error)).to match([%r{\Aerror page scripts/board\.rb: isn't Ruby}])
    end

    it "text: one info line for a page that asks chi for text of the sessions, exit 0; nothing for one that doesn't" do
      with_page("runtime.turns(include_text: true) { nil }\n")
      expect(findings(:info)).to include("info text scripts/board.rb: Page board: this page reads text of your sessions")
      expect(@status).to eq(0)
      with_page("runtime.turns { nil }\n")
      out.truncate(0)
      expect(findings(:info).grep(/reads text/)).to eq([])
    end

    it "keeps every shipped page free of findings" do
      pages = Dir[File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "*", "manifest.yml")].flat_map do |path|
        folder = File.dirname(path)
        Samagotchi::BundleManifest.read(dir: folder).pages.map { |file| File.join(folder, "scripts", file) }
      end
      expect(pages.map { |file| File.basename(file) }).to include("reflect.rb", "schedules.rb", "knowledge.rb")
      pages.each { |file| expect(Samagotchi::BundleCommand::PageCalls.new(File.read(file)).findings).to eq([]), file }
    end

    it "boundary: Pages::Runtime::Unreadable is a stable name" do
      with_page("begin\n  list = runtime.schedules\nrescue Samagotchi::Pages::Runtime::Unreadable => e\n  page e.message\nend\n")
      expect(findings(:warn)).to eq([])
    end
  end

  it "install: a plugin that raises at load names plugin.rb:line" do
    edit("plugin.rb") { |text| text.sub("chi.command(", "raise ArgumentError, \"no word\"\n    chi.command(") }
    refresh!
    expect(findings(:error)).to eq(["error install plugin.rb:7: plugin plugin.rb (bundle check-clean) failed to load: " \
                                    "ArgumentError: no word"])
    expect(@status).to eq(1)
  end

  it "install: --set gives the load a setting" do
    edit("plugin.rb") { |text| text.sub('chi.command("/greet"', 'chi.command("/#{@word}"') } # rubocop:disable Lint/InterpolationCheck
    refresh!
    expect(check("--set", "word=hi")).to include("info registered plugin.rb: command /hi")
  end

  it "boundary: a name internal to chi is a warning" do
    edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "Samagotchi::MemoryPaths.scope_dir(\"system\")") }
    refresh!
    expect(findings(:warn)).to eq(["warn boundary plugin.rb: Samagotchi::MemoryPaths.scope_dir is internal to chi and may break " \
                                   "on a chi upgrade (fix: use chi.* / ctx, or the names docs/plugins.md lists as stable)"])
  end

  it "boundary, installed: only a name this chi no longer has, and it says so" do
    edit("plugin.rb") { |text| text.sub("ctx.notify(@word)", "Samagotchi::Log") }
    refresh!
    expect(installed_findings).to be_empty

    edit("plugin.rb") { |text| text.sub("Samagotchi::Log", "Samagotchi::OldInternal::Thing") }
    refresh!
    expect(installed_findings).to eq(["warn boundary plugin.rb: Samagotchi::OldInternal::Thing is gone from this chi, " \
                                      "so this bundle may fail (fix: use chi.* / ctx, or the names docs/plugins.md lists as stable)"])
  end

  it "hook-event: a chi.on event chi never fires" do
    edit("plugin.rb") { |text| text.sub("chi.on(:after_tool_call)", "chi.on(:after_tool)") }
    refresh!
    expect(findings(:warn)).to eq(["warn hook-event plugin.rb: hook on :after_tool, which chi never fires " \
                                   "(fix: one of #{Samagotchi::Hooks::EVENTS.join(", ")})"])
  end

  it "clash: a name chi ships (the install then forces)" do
    edit("manifest.yml") { |text| text.sub("name: check-clean", "name: btw") }
    expect(findings(:warn)).to eq(["warn clash manifest.yml:3: chi ships a bundle named btw; installing this one replaces chi's " \
                                   "(fix: rename the bundle)"])
    expect(@status).to eq(0)
  end

  it "clash: a session setting --set would read as chi's own is an error, in the install's words (exit 1)" do
    edit("manifest.yml") { |text| text.sub("name: check-clean", "name: recap") + "session_settings: [sentences]\n" }
    expect(findings(:error)).to eq(["error clash manifest.yml:#{File.read(manifest).lines.size}: " \
                                    "#{Samagotchi::SessionConfig.clash("recap", ["sentences"])}"])
    expect(@status).to eq(1)
  end

  it "clash: a same-named bundle installed whose record can't be read is a warning, not skipped" do
    with_env("XDG_CONFIG_HOME" => File.join(tmp, "user-config")) do
      record = File.join(Samagotchi::MemoryPaths.bundles_dir, "check-clean", "manifest.json")
      FileUtils.mkdir_p(File.dirname(record))
      File.write(record, "{broken")
      expect(findings(:warn)).to contain_exactly(
        a_string_matching(/\Awarn clash manifest\.yml:\d+: a bundle named check-clean is installed, but its record can't be read \(.+\) \(fix: rename the bundle/)
      )
    end
  end

  it "trust: a trust_level the author set" do
    edit("manifest.yml") { |text| "#{text}trust_level: reviewed\n" }
    expect(findings(:warn)).to eq(["warn trust manifest.yml:13: trust_level: reviewed is set by the bundle's author " \
                                   "(fix: leave it out unless someone reviewed the bundle)"])
  end

  it "tests: run chi bundle test, on which Ruby and lib" do
    FileUtils.mkdir_p(File.join(dir, "test"))
    File.write(File.join(dir, "test", "greet_test.rb"), "")
    File.write(File.join(dir, "test", "more_test.rb"), "")
    expect(findings(:info).last).to eq("info tests test/: 2 files: run chi bundle test (Minitest on #{RbConfig.ruby}, " \
                                       "-I #{described_class::LIB_DIR})")
  end

  it "install: anything else the sandboxed install raises is one finding, not a trace" do
    allow(Samagotchi::Testing::Install).to receive(:run).and_raise(Errno::EACCES, "/x")
    expect(findings(:error)).to eq(["error install manifest.yml: the sandboxed install failed: Errno::EACCES: " \
                                    "Permission denied - /x"])
    expect(@status).to eq(1)
  end

  it "takes a symlinked path to a shipped bundle as chi's own (no clash or trust warning)" do
    link = File.join(tmp, "linked")
    File.symlink(File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "guardrails"), link)
    expect(check(path: link).grep(/\Awarn (clash|trust) /)).to eq([])
  end

  it "reads nothing of the user's for writing: HOME and XDG dirs stay empty" do
    home = Dir.mktmpdir("check-home-")
    saved = ENV.to_h
    ENV.update("HOME" => home, "XDG_CONFIG_HOME" => File.join(home, ".config"), "XDG_STATE_HOME" => File.join(home, ".local/state"),
               "XDG_DATA_HOME" => File.join(home, ".local/share"), "XDG_CACHE_HOME" => File.join(home, ".cache"))
    check
    expect(@status).to eq(0)
    expect(Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).reject { |f| File.basename(f) == "." }).to eq([])
  ensure
    ENV.replace(saved)
    FileUtils.rm_rf(home)
  end

  it "usage: a PATH that isn't a folder, two PATHs, a bad --set (exit 2)" do
    expect(check(path: File.join(tmp, "nope"))).to eq([])
    expect([@status, err.string]).to eq([2, "chi bundle check: #{tmp}/nope isn't a folder\n"])
    expect(Samagotchi::BundleCommand.new(["check", dir, dir], stdout: out, stderr: err).run).to eq(2)
    expect(Samagotchi::BundleCommand.new(["check", "--set", "nokey", dir], stdout: out, stderr: err).run).to eq(2)
    expect(err.string).to end_with("chi bundle check: --set takes KEY=VALUE, not nokey\n")
  end

  describe "the shipped bundles" do
    Dir[File.join(Samagotchi::Testing::Bundle::SHIPPED_DIR, "*", "manifest.yml")].sort.each do |path|
      name = File.basename(File.dirname(path))
      it "checks #{name} with no errors" do
        lines = check(path: File.dirname(path))
        expect([lines.grep(/\Aerror/), @status]).to eq([[], 0])
      end
    end
  end
end
