# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "samagotchi/plugin/context"
require "samagotchi/peer_mailbox"
require "samagotchi/plugin/peer"

RSpec.describe "Peer subclass seams" do
  let(:peer_class) do
    Class.new(Samagotchi::Plugin::Peer) do
      const_set(:PEER, "echo")
      const_set(:LEGACY_INBOX, "echo-inbox")
      const_set(:LEGACY_OUTBOX, "echo-outbox")
      const_set(:READ_TOOL, "echo_read")
      const_set(:BUNDLE, "echo-peer")
      const_set(:NAME, "Echo")
      const_set(:APP, "Echo App")
      const_set(:COMMAND, "/echo")
      const_set(:TOOL, "echo_send")
      const_set(:TOOL_DESCRIPTION, "Send to Echo.")
      const_set(:TOOL_PARAMS, {}.freeze)
      const_set(:USAGE, "usage: /echo")
      const_set(:STATUS_CARD, "echo")
      const_set(:SKILL_CARD, "echo-skill")
      const_set(:SCRIPTS_DIRS, [].freeze)
      const_set(:INLINE_CHARS, 6_000)

      attr_reader :posted

      private

      def check_hint!(_hint) = nil
      def post(hint, text) = (@posted ||= []) << [hint, text]
      def paired_lines(address) = ["**paired** at #{address}"]
      def transport_line = "echo transport"
      def peer_dir = File.join(Dir.tmpdir, "no-echo-home")
      def send_label = "waiting for Echo"
      def sent_words(kind, title, where) = "waiting: #{kind} / #{title} / #{where}"
      def status_extra_lines(_ctx) = ["extra status"]
    end
  end
  let(:tmpdir) { File.realpath(Dir.mktmpdir("peer-seams")) }
  let(:state_home) { File.join(tmpdir, "state") }
  let(:state_dir) { File.join(state_home, "samagotchi", "sessions").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "gemma4", working_directory: tmpdir)
                       .tap { |s| s.save(state_dir: state_dir) }
  end
  let(:messages) { [{ role: "model", content: "last answer" }] }
  let(:cards) { [] }
  let(:host) do
    Samagotchi::Plugin::Host.new(session_id: -> { session.id }, cwd: -> { tmpdir }, state_dir: -> { state_dir },
                                 messages: -> { messages }, card: ->(**card) { cards << card and card[:id] })
  end
  let(:ctx) do
    Samagotchi::Plugin::Context.new(bundle: "echo-peer", label: "plugin.rb (bundle echo-peer)", settings: {},
                                    host: host, env: { "XDG_STATE_HOME" => state_home })
  end
  let(:plugin) { peer_class.new }
  let(:chi) do
    Class.new do
      def tools = (@tools ||= {})
      def tool(name, _description, **keywords, &block) = tools[name] = keywords.merge(block: block)
      def method_missing(*, **) = nil
      def respond_to_missing?(*) = true
    end.new
  end

  before do
    Samagotchi::PeerMailbox.pair(session.id, "echo", address: "echo:1", from: "spec", state_dir: state_dir)
    plugin.register(chi)
  end

  after { FileUtils.rm_rf(tmpdir) }

  it "uses the subclass's inline limit, label and send words for the tool" do
    text = "x" * 5_000
    tool = chi.tools.fetch("echo_send")

    expect(tool[:label]).to eq("waiting for Echo")
    expect(tool[:block].call({ "kind" => "validate", "title" => "part", "text" => text }, ctx))
      .to start_with("waiting: validate / part / inline.")
    expect(plugin.posted.last.last).to end_with("\n#{text}")
    expect(Dir.glob(File.join(ctx.session_dir, "*.md"))).to be_empty
  end

  it "passes the payload path to the subclass's send words" do
    result = plugin.deliver(ctx, kind: "context", title: "part", text: "x" * 6_001)
    path = plugin.posted.last.last[/payload: (.+?) \(/, 1]

    expect(result).to eq("waiting: context / part / #{path}")
    expect(File.read(path)).to eq("x" * 6_001)
  end

  it "uses the subclass's words in both command sends" do
    expect(plugin.send(:run_command, "validate check this", ctx))
      .to eq("waiting: validate / check this / inline; Echo's answer comes as a message with its text")
    expect(plugin.send(:run_command, "last", ctx)).to eq("waiting: context / chi's last answer: last answer / inline")
  end

  it "adds the subclass's status lines immediately before the transport" do
    plugin.send(:run_command, "", ctx)

    expect(cards.last[:body]).to end_with("\n\nextra status\n\necho transport")
  end
end
