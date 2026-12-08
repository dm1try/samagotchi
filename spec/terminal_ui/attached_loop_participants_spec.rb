# frozen_string_literal: true

require "json"
require "samagotchi/terminal_ui"
require "samagotchi/terminal_ui/attached_loop"
require "samagotchi/terminal_ui/status_row"
require_relative "../support/recording_surface"

# The owner's attached TUI on a reviewed session: a participant's prompts
# led by their name, a line when one is invited, revoked or expires, and
# the status row's count.
RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "participants" do
  let(:screen) { RecordingSurface.new(columns: 100) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s-1234") }
  let(:attached) { described_class.new(client: client, screen: screen, client_id: "tui:1") }
  let(:alex) { { id: "p_aaaa1111", name: "Alex" } }

  before { allow(Samagotchi::ChildrenStatus).to receive(:counts).and_return(nil) }

  def feed(*events)
    events.map { |e| attached.handle_event(JSON.parse(JSON.generate(e))) }
  end

  def snapshot(messages: [], queued: [], current_turn: nil, participants: [alex])
    { type: :snapshot, snapshot: { messages: messages, current_turn: current_turn, queued: queued, event_seq: 9 },
      session_state_snapshot: { status: "idle", message_count: messages.size, participants: participants } }
  end

  it "leads a participant's queued and started prompts with their name; the owner's lines stay as they were" do
    feed(snapshot,
         { type: :turn_enqueued, enqueued_id: "e1", client_id: "participant:p_aaaa1111", prompt: "is step 3 right?",
           delivery: "queue", author: "p:p_aaaa1111" },
         { type: :turn_enqueued, enqueued_id: "e2", client_id: "web:tab", prompt: "mine", delivery: "queue" },
         { type: :turn_started, prompt: "unseen", turn_id: "t1",
           origin: { client_id: "participant:p_bbbb2222", enqueued_id: "e3", author: "p:p_bbbb2222" } })

    expect(screen.lines).to include("Alex ▸ invited> is step 3 right? (queued: runs after this turn)",
                                    "web> mine (queued: runs after this turn)",
                                    "p_bbbb2222 ▸ invited> unseen")
  end

  it "names the participant in the join's last exchange, its queued rows and its running turn" do
    feed(snapshot(messages: [{ role: "user", content: "older", author: "p:p_aaaa1111", author_name: "Alex" },
                             { role: "model", content: "an answer" }],
                  queued: [{ enqueued_id: "e1", client_id: "participant:p_aaaa1111", prompt: "next", author: "p:p_aaaa1111" }],
                  current_turn: { prompt: "now", origin: { client_id: "participant:p_aaaa1111", author: "p:p_aaaa1111" },
                                  events: [] }))

    expect(screen.lines).to include("Alex ▸ invited> older", "Alex ▸ invited> now", "queued Alex ▸ invited> next")
  end

  it "says who joined and who left, and why, and counts them on the status row" do
    allow_any_instance_of(Samagotchi::TerminalUI::StatusRow).to receive(:status_line_enabled?).and_return(true)
    feed(snapshot)
    expect(screen.slots[:status].first).to include("1 participant")

    feed({ type: :participants_changed, participants: [alex, { id: "p_cccc3333", name: "Bot" }],
           joined: [{ id: "p_cccc3333", name: "Bot" }], left: [] },
         { type: :participants_changed, participants: [],
           joined: [], left: [alex.merge(reason: "revoked"), { id: "p_cccc3333", name: "Bot", reason: "expired" }] })

    expect(screen.lines).to eq(["participants> Bot joined (p_cccc3333)",
                                "participants> Alex left: their link was revoked",
                                "participants> Bot left: their link expired"])
    expect(screen.slots[:status]).to be_nil
    # One who left is still named on a line of theirs.
    feed({ type: :turn_enqueued, enqueued_id: "e1", client_id: "participant:p_cccc3333", prompt: "late", author: "p:p_cccc3333" })
    expect(screen.lines.last).to eq("Bot ▸ invited> late")
  end

  it "cleans a name before it reaches the terminal" do
    feed(snapshot(participants: [{ id: "p_aaaa1111", name: "Al\e[31mex\n[x]" }]),
         { type: :turn_enqueued, enqueued_id: "e1", client_id: "participant:p_aaaa1111", prompt: "hi", author: "p:p_aaaa1111" })
    expect(screen.lines.last).to eq("Al 31mex x ▸ invited> hi")
  end
end

# /share and /participants are the participants bundle's private commands
# (core's own are fallbacks): a typed one goes held to the worker, its
# answer printed in this terminal only, never a prompt; every join and
# leave prints, one made here too.
RSpec.describe Samagotchi::TerminalUI::AttachedLoop, "/share and /participants" do
  let(:screen) { RecordingSurface.new(columns: 100) }
  let(:client) { instance_double(Samagotchi::BridgeClient, session_id: "s-1234") }
  let(:attached) { described_class.new(client: client, screen: screen, client_id: "tui:1", state_dir: "/state") }
  let(:alex) { { id: "p_aaaa1111", name: "Alex" } }
  let(:link) { "http://10.0.0.2:4567/?token=chp_LINKMARK#s=s-1234" }

  before do
    allow(Samagotchi::ChildrenStatus).to receive(:counts).and_return(nil)
    allow(client).to receive(:post_turn)
  end

  def held(status, body) = Samagotchi::BridgeClient::Response.new(status: status, body: JSON.generate(body))

  def changed(joined: [], left: [])
    attached.handle_event(JSON.parse(JSON.generate({ type: :participants_changed, participants: joined, joined: joined, left: left })))
  end

  it "sends a typed /share held, mid-turn too, and prints its reply here: the rows and the link whole" do
    reply = { title: "Participants", body: nil, warn: "s-1234: a participant's turns act",
              rows: [{ title: "Alex", note: "seen never", sub: "$0.00 of $2.00 · 0 turns", dot: "off", state: nil, group: nil }],
              secret: { text: link, label: "Alex's link", note: "Alex's link: shown once", qr: true },
              actions: [{ label: "Revoke", row: 0, primary: false, confirm: "Revoke Alex's link?", open: false,
                          command: "/participants", private: true, values: { action: "revoke", who: "p_aaaa1111" }, ask: [], url: nil }] }
    allow(client).to receive(:post_command).with(line: "/share Alex --cap 2", client_id: "tui:1", held: true)
                                           .and_return(held(200, { status: "ok", output: "", field: nil, reply: reply }))
    attached.instance_variable_set(:@running, true)
    # The worker's listing names the bundle's two (over core's fallbacks).
    listing = [{ name: "/share", source: "participants", private: true, params: [{ name: "name", rest: true }] },
               { name: "/participants", source: "participants", private: true,
                 params: [{ name: "action" }, { name: "who" }, { name: "dollars", type: "number" }] }]
    attached.instance_variable_set(:@command_registry, Samagotchi::Commands::Registry.from_listing(
      listing, base: Samagotchi::SessionCommandCatalog.builtin_registry
    ))

    attached.send(:submit_line, "/share Alex --cap 2")

    text = screen.lines.join("\n")
    expect(text).to include("Alex", "$0.00 of $2.00", "→ /participants revoke p_aaaa1111")
    expect(text.split("\n")).to include(link)
    expect(client).not_to have_received(:post_turn)
  end

  it "prints the fallback's words when the worker has no participants bundle" do
    allow(client).to receive(:post_command).with(line: "/participants", client_id: "tui:1", held: true).and_return(
      held(200, { status: "error", output: "/participants: #{Samagotchi::SessionCommandCatalog::PARTICIPANTS_FALLBACK}",
                  field: nil, reply: nil })
    )

    attached.send(:submit_line, "/participants")

    expect(screen.lines.join("\n")).to include("/participants: needs the participants bundle of this chi")
  end

  it "says to restart a worker older than this chi, which has no such command" do
    allow(client).to receive(:post_command)
      .and_return(held(400, { error: "unknown_command", detail: "unknown command: /share" }))

    attached.send(:submit_line, "/share Alex")

    expect(screen.lines.last).to eq(Samagotchi::BridgeClient.stale_worker_message("s-1234", cant: "run /share"))
  end

  it "refuses /cut of it here in the fallback's words: nothing sent" do
    allow(client).to receive(:post_command)

    attached.send(:submit_line, "/cut /share Alex")

    expect(screen.lines.last).to eq("refused: /share: #{Samagotchi::SessionCommandCatalog::PARTICIPANTS_FALLBACK}")
    expect(client).not_to have_received(:post_command)
    expect(client).not_to have_received(:post_turn)
  end

  it "prints every join and leave, one this terminal made too" do
    allow(client).to receive(:post_command).and_return(held(200, { status: "ok", output: "done", field: nil, reply: nil }))
    attached.send(:submit_line, "/share Alex")
    changed(joined: [alex])
    expect(screen.lines.last).to eq("participants> Alex joined (p_aaaa1111)")

    attached.send(:submit_line, "/participants revoke p_aaaa1111")
    changed(left: [alex.merge(reason: "revoked")])
    expect(screen.lines.last).to eq("participants> Alex left: their link was revoked")
  end
end
