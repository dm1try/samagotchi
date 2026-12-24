# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "digest"
require "samagotchi/engine"
require "samagotchi/session"
require "samagotchi/session_commands"
require "samagotchi/turn_flow"
require "samagotchi/memory_bundle/installer"

# A peer bundle's cards and lines are marked peers: true (EventRoutes#route,
# by PeerRegistry), whatever the bundle's name: an open page reads its peers
# list again on them (stream_handlers.js). Real bundles in a real Engine.
RSpec.describe "The peers mark on a bundle's cards and lines" do
  let(:tmpdir) { Dir.mktmpdir("peer-mark-") }
  let(:engine) { Samagotchi::Engine.new(client: instance_double(Samagotchi::Client, complete: nil)) }
  let(:commands) do
    Samagotchi::SessionCommands.new(engine: engine, turn_flow: Samagotchi::TurnFlow.new(engine: engine),
                                    default_model: "Gemma-4B-it", registry: engine.command_registry)
  end
  let(:seen) { [] }

  around { |example| with_config_home(File.join(tmpdir, "config")) { example.run } }

  around do |example|
    with_env("SAMAGOTCHI_DEFAULT_MODEL" => "Gemma-4B-it", "XDG_STATE_HOME" => File.join(tmpdir, "state")) { example.run }
  end

  before do
    FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
    allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("")
  end

  after { FileUtils.rm_rf(tmpdir) }

  def install(name, source)
    dir = File.join(tmpdir, "src-#{name}")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "plugin.rb"), source)
    File.write(File.join(dir, "manifest.yml"),
               YAML.dump("name" => name, "version" => "1.0.0", "files" => {},
                         "plugin" => { "file" => "plugin.rb", "sha256" => "sha256:#{Digest::SHA256.hexdigest(source)}" }))
    Samagotchi::MemoryBundle::Installer.new(source: dir, name: name, scope: "system", strict: true).run
  end

  def start!
    engine.session = Samagotchi::Session.new_session(mode: "assist", model_name: "Gemma-4B-it", working_directory: tmpdir)
    engine.subscribe(observer: ->(event) { seen << event if %i[card hook_notice].include?(event[:type]) })
  end

  it "marks the status card and the ended wait's line of a peer bundle with a name of its own" do
    install("acme-link", <<~RUBY)
      require "samagotchi/plugin/peer"

      class Plugin < Samagotchi::Plugin::Peer
        PEER = "acme"
        BUNDLE = "acme-link"
        NAME = "Acme"
        APP = "Acme"
        COMMAND = "/acme"
        TOOL = "acme_send"
        READ_TOOL = "acme_read"
        TOOL_DESCRIPTION = "Send to Acme."
        TOOL_PARAMS = {}.freeze
        USAGE = "usage: /acme"
        STATUS_CARD = "acme"
        SKILL_CARD = "acme-skill"
        LEGACY_INBOX = nil
        LEGACY_OUTBOX = nil
        SCRIPTS_DIRS = [].freeze

        private

        def transport_line = "by Acme"
        def peer_dir = File.join(Dir.tmpdir, "no-acme-home")
        def setup_paragraph(_ctx) = "no setup"
      end
    RUBY
    start!

    engine.running_anytime { commands.run("/acme") }
    engine.peer_wait_ended("acme")

    expect(seen.map { |event| [event[:type], event[:source] || event[:hook], event[:peers]] })
      .to eq([[:card, "acme-link", true], [:hook_notice, "plugin.rb (bundle acme-link)", true]])
    expect(seen.last[:text]).to start_with("No Acme session came in 10 min")
  end

  it "leaves a card and a line of a bundle that declared no peer unmarked" do
    install("plain", <<~RUBY)
      class Plugin
        def register(chi)
          chi.command("/plain", "says") do |_args, ctx|
            ctx.card(title: "A card")
            ctx.notify("a line")
          end
        end
      end
    RUBY
    start!

    commands.run("/plain")

    expect(seen.map { |event| event[:type] }).to eq(%i[card hook_notice])
    expect(seen).to all(satisfy { |event| !event.key?(:peers) })
  end
end
