# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "json"
require "rack/mock"
require "samagotchi/web/app"
require "samagotchi/session"
require "samagotchi/memory_bundle/installer"
require "samagotchi/plugin/chips"
require "yaml"
require_relative "../support/transition_holder"
require_relative "../support/old_participants_manifest"

# The session bar's attached context: list, one source's text, and detach
# (a session's source) or mute (a project's, for this session).
RSpec.describe Samagotchi::Web::App, "attached context" do
  include TransitionHolder
  include OldParticipantsManifest

  let(:tmpdir) { Dir.mktmpdir("web-context") }
  let(:state_dir) { File.join(tmpdir, "samagotchi", "sessions").tap { |d| FileUtils.mkdir_p(d) } }
  let(:repo) { File.join(tmpdir, "app").tap { |d| FileUtils.mkdir_p(File.join(d, ".git")) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "TestModel", working_directory: repo).tap do |s|
      s.save(state_dir: state_dir)
    end
  end
  let(:own) { Samagotchi::ContextSources.session_location(session.id, state_dir: state_dir) }
  let(:project) { Samagotchi::ContextSources.project_location_for(session.project_root, state_dir: state_dir) }
  let(:app) { described_class.new(state_dir: state_dir, session_class: Samagotchi::Session, bridge_wait_timeout: 0) }

  after { FileUtils.rm_rf(tmpdir) }

  def call(path, method: "GET", body: nil)
    env = Rack::MockRequest.env_for(path, "HTTP_HOST" => "127.0.0.1", method: method,
                                          input: body && JSON.generate(body), "CONTENT_TYPE" => "application/json")
    status, _headers, chunks = app.call(env)
    [status, JSON.parse(chunks.to_a.join)]
  end

  def add(location, name, cmd: nil, why: nil, hint: nil)
    location.add(Samagotchi::ContextSources::Source.new(name: name, cmd: cmd, every_seconds: cmd ? 60 : nil, why: why,
                                                        hint: hint, scope: location.scope, added_by: "cli", created_at: nil))
  end

  def push(location, name, text, summary: nil)
    location.record_text(name, Samagotchi::ContextSources::Fetched.new(text: text, summary: summary, wake: false, hint: nil))
  end

  it "lists no peer for sources named like an older bundle's pairing, and keeps no answer line for their pushes" do
    add(own, "claude-outbox")
    add(own, "codex-inbox")
    path = "/api/sessions/#{session.id}/context/claude-outbox/push"
    expect(call(path, method: "POST", body: { text: "private answer", summary: "VERDICT OK", re: "s-a", wake: false }).first).to eq(200)
    expect(call("/api/sessions/#{session.id}/peers").last).to eq("peers" => [])
    expect(Samagotchi::PeerExchanges.read(session.id, state_dir: state_dir)).to be_empty
    expect(call("/api/sessions/11111111-2222-3333-4444-555555555555/peers").first).to eq(404)
  end

  it "lists the sources with what the chips show, never a command" do
    add(own, "pr-1", why: "the PR", hint: "https://x/1")
    push(own, "pr-1", "body", summary: "2 new comments")
    add(project, "ci", cmd: "secret-token-cmd")
    own.record_error("pr-1", "exit 1: boom")
    own.update_subscription("pr-1") { |sub| sub.with(read: Samagotchi::ContextSources.revision_of("body")) }

    status, body = call("/api/sessions/#{session.id}/context")

    expect(status).to eq(200)
    expect(body["sources"]).to match([
      include("name" => "pr-1", "scope" => "session", "kind" => "push", "why" => "the PR",
              "hint" => "https://x/1", "summary" => "2 new comments",
              "error" => "exit 1: boom", "has_text" => true, "unread" => false, "muted" => false),
      include("name" => "ci", "scope" => "project", "kind" => "cmd", "has_text" => false,
              "unread" => false)
    ])
    expect(JSON.generate(body)).not_to include("secret-token-cmd")
  end

  it "draws a source named <peer>-inbox / -outbox as any other: no peer, no leg" do
    add(own, "claude-inbox", hint: "/tmp/sock")
    add(own, "claude-outbox")

    rows = call("/api/sessions/#{session.id}/context")[1]["sources"]

    expect(rows.map { |row| row["name"] }).to contain_exactly("claude-inbox", "claude-outbox")
    expect(rows).to all(satisfy { |row| !row.key?("peer") && !row.key?("leg") && !row.key?("label") })
    expect(call("/api/sessions/#{session.id}/context/claude-outbox")[1]).not_to include("peer", "leg")
  end

  it "shows one source's text, and 404s an unknown or bad name and an unknown session" do
    add(own, "notes")
    push(own, "notes", "the text")

    expect(call("/api/sessions/#{session.id}/context/notes")).to match([200, include("text" => "the text", "unread" => true)])
    expect(call("/api/sessions/#{session.id}/context/nope").first).to eq(404)
    expect(call("/api/sessions/#{session.id}/context/nope"))
      .to eq([404, { "error" => "context_missing", "detail" => "no source nope" }])
    expect(call("/api/sessions/#{session.id}/context/Bad..Name").first).to eq(404)
    expect(call("/api/sessions/11111111-2222-3333-4444-555555555555/context").first).to eq(404)
    expect(call("/api/sessions/#{session.id}/context/nope?own=1", method: "DELETE"))
      .to eq([404, { "error" => "context_missing", "detail" => "no source nope" }])
    expect(call("/api/sessions/#{session.id}/context/nope/push", method: "POST", body: { text: "new" }))
      .to eq([404, { "error" => "context_missing", "detail" => "no source nope" }])
  end

  describe "a row's provider and group" do
    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

    # Installed as chi installs it: the record and its kept manifest.yml.
    def install_bundle(name, extra = {})
      source_dir = File.join(tmpdir, "src-#{name}")
      FileUtils.mkdir_p(source_dir)
      File.write(File.join(source_dir, "manifest.yml"), YAML.dump(
        { "name" => name, "version" => "1.0.0", "scope" => "system", "files" => {},
          "context_providers" => [{ "match" => '\Ahttps://example\.com/pull/(\d+)', "name" => 'pr-\1', "cmd" => "true" }] }
          .merge(extra)
      ))
      Samagotchi::MemoryBundle::Installer.new(source: source_dir, name: name, scope: "system", strict: true).run
    end

    # A source as an older chi stored it: its provider, nothing about a group.
    def add_from(location, name, provider)
      location.add(Samagotchi::ContextSources::Source.new(name: name, cmd: "true", every_seconds: 60, why: nil, hint: nil,
                                                          scope: location.scope, added_by: "cli", created_at: nil,
                                                          provider: provider))
    end

    it "gives each source its bundle and that bundle's context_group label, read once per bundle; none without either" do
      install_bundle("prs", "context_group" => "PRs")
      install_bundle("plain")
      add_from(own, "pr-1", "prs")
      add(own, "ci", cmd: "true")
      add_from(own, "pr-2", "prs")
      add_from(own, "x-1", "plain")
      add_from(own, "gone-1", "uninstalled")
      allow(Samagotchi::ContextProviders).to receive(:group_label).and_call_original

      body = call("/api/sessions/#{session.id}/context").last

      expect(body["sources"].map { |row| row.values_at("name", "provider", "group") })
        .to eq([["ci", nil, nil], ["gone-1", "uninstalled", nil], %w[pr-1 prs PRs], %w[pr-2 prs PRs],
                ["x-1", "plain", nil]])
      expect(Samagotchi::ContextProviders).to have_received(:group_label).with("prs").once
      expect(call("/api/sessions/#{session.id}/context/pr-2").last).to include("provider" => "prs", "group" => "PRs")
    end
  end

  describe "the bundles' own chips (ctx.chips)" do
    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

    def install(name)
      dir = File.join(Samagotchi::MemoryPaths.system_dir, ".bundles", name)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "manifest.json"), JSON.generate("name" => name, "version" => "1.0.0", "files" => {}))
    end

    def set_chip(bundle, name, **chip)
      Samagotchi::SessionChips.new(session.id, state_dir: state_dir).update(bundle) do |mine|
        mine.merge(name => Samagotchi::Plugin::Chips.build(state: :ok, dot: false, title: nil, at: nil, body: "",
                                                           actions: [], **chip))
      end
    end

    let(:app) { described_class.new(state_dir: state_dir, session_class: Samagotchi::Session, bridge_wait_timeout: 0, markdown: true) }

    it "lists an installed bundle's chips with the body rendered, an uninstalled one's left out, no worker needed" do
      install("cost-cap")
      set_chip("cost-cap", "cap", label: "cap · $4.10 of $5.00", state: :warn, title: "82%",
                                  body: "Used **$4.10**.\n\n<script>x</script>",
                                  actions: [{ label: "Raise to $10", command: "/cap 10", primary: true }])
      set_chip("gone", "x", label: "gone")

      status, body = call("/api/sessions/#{session.id}/context")

      expect(status).to eq(200)
      expect(body["chips"]).to match([include("key" => "chip:cost-cap/cap", "bundle" => "cost-cap", "name" => "cap",
                                              "label" => "cap · $4.10 of $5.00", "state" => "warn", "dot" => false,
                                              "title" => "82%", "at" => nil,
                                              "actions" => [{ "label" => "Raise to $10", "command" => "/cap 10",
                                                              "primary" => true }])])
      expect(body["chips"].first["body_html"]).to include("<strong>$4.10</strong>")
      expect(body["chips"].first["body_html"]).not_to include("<script>")
    end

    it "is an empty list for a session with none" do
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("chips" => [])
    end
  end

  describe "the bundles' declared panels (panels:)" do
    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

    let(:app) { described_class.new(state_dir: state_dir, session_class: Samagotchi::Session, bridge_wait_timeout: 0, markdown: true) }
    let(:share) { { "name" => "share", "slot" => "session_bar", "label" => "participants", "blocks" => [{ "text" => "who" }] } }

    # Installed as chi installs it, the panels in its kept manifest.yml.
    def install_panels(name, panels, requires_chi: nil, chi_version: Samagotchi::VERSION, message_actions: nil)
      source_dir = File.join(tmpdir, "src-#{name}")
      FileUtils.mkdir_p(source_dir)
      File.write(File.join(source_dir, "manifest.yml"), YAML.dump(
        { "name" => name, "version" => "1.0.0", "scope" => "system", "files" => {}, "panels" => panels,
          "requires_chi" => requires_chi, "message_actions" => message_actions }.compact
      ))
      # force: a shipped name (participants) is installed from this source as --force would.
      Samagotchi::MemoryBundle::Installer.new(source: source_dir, name: name, scope: "system", strict: true,
                                              chi_version: chi_version, force: true).run
    end

    it "gives the owner the session_bar panels, text rendered, by bundle then name, with no worker" do
      install_panels("participants", [{ "name" => "rules", "slot" => "participant_bar",
                                        "visible_to" => "participants.view", "blocks" => [{ "text" => "rules" }] }])
      install_panels("notes", [{ "name" => "zz", "slot" => "session_bar", "label" => "notes",
                                 "blocks" => [{ "text" => "**hi**\n\n<script>x</script>" }] },
                               { "name" => "aa", "slot" => "session_bar", "label" => "a", "blocks" => [{ "text" => "a" }] }])

      status, body = call("/api/sessions/#{session.id}/context")

      expect(status).to eq(200)
      expect(body["panels"].map { |row| row["key"] }).to eq(%w[panel:notes/aa panel:notes/zz])
      text = body["panels"][1]["blocks"].first
      expect(text.keys).to eq(%w[type html])
      expect(text["html"]).to include("<strong>hi</strong>")
      expect(text["html"]).not_to include("<script>")
    end

    # participants 0.2.0 (0.205.0's, its who-block) until chi update: still
    # usable, its panels: a problem read as none, so no row and nothing raised.
    it "draws no row for an installed participants 0.2.0, which stays usable with its panels a problem" do
      install_old_participants!(tmpdir)
      standing = Samagotchi::InstalledBundles.standing("participants")
      expect(standing).to be_usable
      expect(standing.record.manifest.panels).to eq([])
      expect(standing.record.manifest.problems)
        .to include("panels" => "panels: share: the participants block is gone (participants before 0.3.0): chi update")

      status, body = call("/api/sessions/#{session.id}/context")

      expect(status).to eq(200)
      expect(body["panels"]).to eq([])
    end

    # A view: panel's row: the bundle's words (panels.json) only while the
    # worker is live; else the manifest's label, no dot, rev 0.
    it "gives a view panel's row the bundle's words and rev while the worker is live, the manifest's label otherwise" do
      view = { "name" => "share", "slot" => "session_bar", "label" => "participants", "title" => "Participants",
               "view" => "/participants" }
      install_panels("participants", [view])
      dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "panels.json"), JSON.generate(
        "participants" => { "share" => { "label" => "2 participants", "title" => "Participants: Alex, Bo", "dot" => "off",
                                         "dot_until" => "2026-12-08T10:02:00Z", "state" => "ok", "rev" => 3 } }
      ))
      idle = { "key" => "panel:participants/share", "bundle" => "participants", "name" => "share", "slot" => "session_bar",
               "label" => "participants", "title" => "Participants", "view" => "/participants", "version" => "1.0.0",
               "tip" => nil, "dot" => nil, "dot_until" => nil, "state" => nil, "rev" => 0 }

      expect(call("/api/sessions/#{session.id}/context")[1]["panels"]).to eq([idle])

      allow(Samagotchi::WorkerLink).to receive(:resolve).and_return(instance_double(Samagotchi::WorkerLink::Live, live?: true))
      expect(call("/api/sessions/#{session.id}/context")[1]["panels"]).to eq(
        [idle.merge("label" => "2 participants", "tip" => "Participants: Alex, Bo", "dot" => "off",
                    "dot_until" => "2026-12-08T10:02:00Z", "state" => "ok", "rev" => 3)]
      )
    end

    describe "their buttons on an answer (message_actions:)" do
      let(:aside) { { "name" => "aside", "on" => "answer", "label" => "Ask aside", "title" => "T", "command" => "/note about {turn}" } }

      def install_buttons(name, *actions, **)
        install_panels(name, nil, message_actions: actions, **)
      end

      def keys = call("/api/sessions/#{session.id}/context")[1]["message_actions"].map { |row| row["key"] }

      it "gives the owner the buttons by bundle then as listed, with no worker, never one of chi's own commands" do
        expect(call("/api/sessions/#{session.id}/context")[1]).to include("message_actions" => [])
        install_buttons("notes", aside, aside.merge("name" => "aa"), aside.merge("name" => "m", "command" => "/model {turn}"))
        install_buttons("later", aside.except("title"))
        install_buttons("future", aside, requires_chi: ">= 999.0.0", chi_version: "999.0.0")

        expect(keys).to eq(%w[action:later/aside action:notes/aside action:notes/aa])
        expect(call("/api/sessions/#{session.id}/context")[1]["message_actions"][1]).to eq(
          aside.merge("key" => "action:notes/aside", "bundle" => "notes")
        )
      end

      it "gives a participant none" do
        install_buttons("notes", aside)
        participant = Samagotchi::Web::Principal.new(kind: :participant, grant: nil)
        none_out = Samagotchi::SessionBundles.new(nil)
        expect(app.message_action_rows(participant, bundles: none_out)).to eq([])
        expect(app.message_action_rows(Samagotchi::Web::Principal::OWNER, bundles: none_out).size).to eq(1)
      end

      describe "web.hidden_message_actions" do
        before do
          install_buttons("notes", aside, aside.merge("name" => "other"))
          install_buttons("later", aside)
        end

        def hide(value)
          File.write(File.join(tmpdir, "config", "samagotchi", "config.yml"), YAML.dump("web" => { "hidden_message_actions" => value }))
          keys
        end

        it "hides a bundle's, one button, or all of them, as a list or |-separated" do
          expect(hide(["notes"])).to eq(["action:later/aside"])
          expect(hide(["notes/aside"])).to eq(%w[action:later/aside action:notes/other])
          expect(hide("notes/other | later")).to eq(["action:notes/aside"])
          expect(hide(["all"])).to eq([])
        end

        it "hides nothing for a name that matches nothing, an empty list or a wrong type" do
          every = %w[action:later/aside action:notes/aside action:notes/other]
          expect(hide(%w[gone notes/gone])).to eq(every)
          expect(hide([])).to eq(every)
          expect(hide({ "notes" => true })).to eq(every)
        end
      end
    end

    # Bundles on demand: by the session's saved list, with no worker running.
    it "leaves out the panels, buttons and chips of a bundle that is out of the session, and only in that session" do
      source = "class Plugin\n  def register(chi) = nil\nend\n"
      %w[later notes].each do |name|
        src = File.join(tmpdir, "src-#{name}")
        FileUtils.mkdir_p(src)
        File.write(File.join(src, "plugin.rb"), source)
        File.write(File.join(src, "manifest.yml"), YAML.dump(
          "name" => name, "version" => "1.0.0", "scope" => "system", "files" => {}, "panels" => [share],
          "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" },
          "message_actions" => [{ "name" => "aside", "on" => "answer", "label" => "Ask", "command" => "/note about {turn}" }]
        ))
        Samagotchi::MemoryBundle::Installer.new(source: src, name: name, scope: "system", strict: true).run
      end
      dir = Samagotchi::Session.session_dir(session.id, state_dir: state_dir)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "chips.json"), JSON.generate(%w[later notes].to_h { |name| [name, { "c" => { "label" => name } }] }))
      shown = lambda do
        body = call("/api/sessions/#{session.id}/context")[1]
        %w[panels message_actions chips].map { |key| body[key].map { |row| row["bundle"] } }
      end
      expect(shown.call).to eq([%w[later notes]] * 3)

      session.bundles_out = ["later"]
      session.save(state_dir: state_dir)
      expect(shown.call).to eq([%w[notes]] * 3)
      # The page leaves its renderers' blocks as code by out_bundles.
      expect(call("/api/sessions/#{session.id}")[1]["commands"]).to include(a_hash_including("name" => "/later", "out" => "later"))
      expect(call("/api/sessions/#{session.id}")[1]).to include("out_bundles" => ["later"])
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("out_bundles" => ["later"])
    end

    it "leaves out a bundle this chi can't use, and is an empty list with none" do
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("panels" => [])
      install_panels("future", [share], requires_chi: ">= 999.0.0", chi_version: "999.0.0")
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("panels" => [])
    end
  end

  describe "POST: a URL through an installed bundle's provider" do
    around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

    def install_provider
      dir = File.join(Samagotchi::MemoryPaths.system_dir, ".bundles", "prs")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "manifest.json"), JSON.generate(
        "name" => "prs", "version" => "1.0.0", "files" => {},
        "context_providers" => [{ "match" => '\Ahttps://example\.com/pull/(\d+)', "name" => 'pr-\1',
                                  "cmd" => "ruby {bundle_dir}/scripts/pr.rb {url}", "why" => "a PR" }]
      ))
    end

    it "attaches it to the session, by the web; the list says a URL can be added once a provider is installed" do
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("can_add_url" => false)
      install_provider
      expect(call("/api/sessions/#{session.id}/context")[1]).to include("can_add_url" => true)

      status, body = call("/api/sessions/#{session.id}/context", method: "POST",
                                                                  body: { url: " https://example.com/pull/9 ", why: "review" })

      expect([status, body]).to eq([201, { "status" => "attached", "name" => "pr-9", "movable" => true }])
      expect(own.source("pr-9")).to have_attributes(provider: "prs", added_by: "web", why: "review",
                                                    hint: "https://example.com/pull/9", scope: "session")
    end

    it "refuses a URL no provider knows, anything but http(s), a name already attached and a bad body" do
      install_provider
      path = "/api/sessions/#{session.id}/context"

      expect(call(path, method: "POST", body: { url: "https://nope.example/1" }))
        .to eq([422, { "error" => "no_provider", "detail" => "no installed bundle resolves https://nope.example/1" }])
      expect(call(path, method: "POST", body: { url: "file:///etc/passwd" }).first).to eq(422)
      expect(call(path, method: "POST", body: { cmd: "rm -rf /" }).first).to eq(400)
      expect(call(path, method: "POST", body: { url: "https://example.com/pull/9" }).first).to eq(201)
      expect(call(path, method: "POST", body: { url: "https://example.com/pull/9" }))
        .to match([409, include("error" => "exists")])
      expect(call("/api/sessions/11111111-2222-3333-4444-555555555555/context", method: "POST",
                                                                                body: { url: "https://example.com/pull/1" }).first).to eq(404)
    end
  end

  # A continue copies the session's own sources: no change while a transition holds its lock.
  it "refuses a detach 423 context_busy while a transition holds the session's lock, the source kept" do
    add(own, "mine")
    holding_transition(session.id, state_dir: state_dir) do
      status, body = call("/api/sessions/#{session.id}/context/mine?own=1", method: "DELETE")
      expect([status, body["error"]]).to eq([423, "context_busy"])
      expect(call("/api/sessions/#{session.id}/context/mine", method: "DELETE").first).to eq(423)
    end
    expect(own.source("mine")).not_to be_nil
  end

  it "detaches a session's source and mutes a project's for this session only" do
    add(own, "mine")
    add(project, "ours")

    expect(call("/api/sessions/#{session.id}/context/mine", method: "DELETE")).to eq([200, { "status" => "detached", "name" => "mine" }])
    expect(call("/api/sessions/#{session.id}/context/ours", method: "DELETE")).to eq([200, { "status" => "muted", "name" => "ours" }])
    expect(own.source("mine")).to be_nil
    expect(project.source("ours")).not_to be_nil
    expect(own.muted?("ours")).to be(true)
    expect(call("/api/sessions/#{session.id}/context")[1]["sources"]).to match([include("name" => "ours", "muted" => true)])
  end
end
