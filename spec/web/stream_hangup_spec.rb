# frozen_string_literal: true

require "socket"
require "tmpdir"
require "spec_helper"
require "samagotchi/engine"
require "samagotchi/bridge"
require "support/bridge_parts"
require "samagotchi/owner_lock"
require "samagotchi/session"
require "samagotchi/session_manager"
require "samagotchi/web/app"
require "support/test_kernel"
require_relative "../support/web_server"

# A closed browser tab frees the worker's proxied stream at chi web's next
# STREAM_POLL, not at the worker's next heartbeat write: a real worker
# Bridge (a test Engine, a 30 s heartbeat, so no ping comes to fail on the
# dead socket), chi web's App on WEBrick (the real hijack path) and a raw
# socket as the browser. ProxyStreamBody.peer_open?'s variants are units in
# spec/web/proxy_stream_body_spec.rb.
RSpec.describe "chi web's proxied stream when the browser's socket closes" do
  include BridgeParts

  let(:tmpdir) { Dir.mktmpdir("web-stream-hangup") }
  let(:bridges) { [] }
  let(:session) do
    Samagotchi::Session.new_session(mode: "assist", model_name: "m", working_directory: tmpdir).tap do |made|
      made.save(state_dir: tmpdir)
    end
  end
  let(:app) { Samagotchi::Web::App.new(manager: Samagotchi::SessionManager, state_dir: tmpdir, bridge_wait_timeout: 2) }

  around do |example|
    WebMock.allow_net_connect! if defined?(WebMock)
    example.run
  ensure
    WebMock.disable_net_connect! if defined?(WebMock)
  end

  before do
    @lock = Samagotchi::OwnerLock.acquire(Samagotchi::Session.session_dir(session.id, state_dir: tmpdir), kind: "worker")
    @web = WebServer.start(app)
  end

  after do
    @browser&.close unless @browser&.closed?
    bridges.each(&:stop)
    @web&.stop
    @lock&.release
    FileUtils.rm_rf(tmpdir)
  end

  def start_worker
    engine = @engine = Samagotchi::Engine.new(client: test_client, kernel: test_kernel)
    Samagotchi::Bridge.new(engine: engine, **bridge_parts(engine), state_dir: tmpdir, session_id: session.id,
                           heartbeat_interval: 30, input_format: Samagotchi::SessionInbox::INPUT_FORMAT).tap do |bridge|
      bridge.start
      bridges << bridge
    end
  end

  # The browser's stream through chi web, read up to its snapshot.
  def open_browser_stream(bridge)
    @browser = TCPSocket.new("127.0.0.1", @web.port)
    @browser.write("GET /api/sessions/#{session.id}/stream?snapshot=1 HTTP/1.1\r\nHost: 127.0.0.1:#{@web.port}\r\n\r\n")
    @received = +""
    wait_for("the snapshot through chi web", timeout: 10) { browser_read != :eof && @received.include?("event: snapshot") }
    wait_for("the proxied stream to open") { bridge.open_streams == 1 }
    expect(bridge.open_streams_except(nil)).to eq(1)
  end

  # Reads what the browser has, into @received.
  # @return [:eof, nil] :eof once chi web closed the browser's stream
  def browser_read
    chunk = @browser.read_nonblock(4096, exception: false)
    return :eof if chunk.nil?

    @received << chunk if chunk.is_a?(String)
    nil
  end

  it "frees the worker's stream within 2 s when the browser's socket closes, with the worker quiet" do
    bridge = start_worker
    open_browser_stream(bridge)

    @browser.close

    wait_for("the worker to stop counting the dead tab's stream", timeout: 2) { bridge.open_streams_except(nil).zero? }
  end

  # The other side of the peer check: a live, quiet tab is never taken for
  # a closed one, across several STREAM_POLL waits.
  it "keeps a live browser's stream open across polls and delivers the worker's next event to it" do
    bridge = start_worker
    open_browser_stream(bridge)

    ended = wait_until(timeout: 1.2) { bridge.open_streams_except(nil) != 1 || browser_read == :eof }
    expect(ended).to be_falsey
    expect(bridge.open_streams_except(nil)).to eq(1)

    @engine.event_log.announce(type: :chips_updated, session_id: session.id, peers: true)
    wait_for("the worker's event at the browser") do
      browser_read != :eof && @received.include?("event: chips_updated")
    end

    @browser.close
    wait_for("the worker to stop counting the closed tab's stream", timeout: 2) { bridge.open_streams_except(nil).zero? }
  end
end
