# frozen_string_literal: true

require "json"

# A recorded session for the participant stream's characterization and the
# projector's spikes (spec/web/participant_stream_golden_spec.rb,
# spec/participants/projector_spike_spec.rb): its owner events as a
# Bridge's ring holds them (each with its event_seq) and its saved messages,
# one consistent pair. Built from the shared turn-drawing scenarios
# (spec/shared/turn_drawings/: tools, a question, a merged line and a
# delegate's report, a canceled and a failed turn, a pair participant's)
# and turns of its own: a private key block split over chunks, one split
# over two texts by a tool call, one a canceled turn leaves open, a BEGIN
# line split over chunks, a restarted step, a secret over two chunks, a
# line long enough for the hard cut, and the queue (the viewer's own turn
# and another person's, queued, taken back, run).
module ParticipantStreamSession
  SCENARIO_DIR = File.expand_path("../shared/turn_drawings", __dir__)
  AT = "2026-11-08T10:00:00.000+01:00"
  # The viewer: the pair scenario's participant.
  AUTHOR = "p:abc"
  CWD = "/work/proj"
  HOME = "/home/owner"
  EPOCH = "ep"
  # What no participant output may hold: the key blocks' bodies and the
  # secret's value.
  KEY_TEXT = %w[QUJD REstd b3Bl nNzaC1rZXk MHQC KEYBODY ghp_ABCDEFGHIJ KLMNOPQRSTUVWXYZ].freeze

  module_function

  def viewer(author: AUTHOR)
    Samagotchi::Redact::Viewer.new(author: author, cwd: CWD, home: HOME)
  end

  # The session: {events:, messages:}, string keys (the stream's JSON), each
  # event stamped with its event_seq (1, 2, …). +author+ the viewer's (a
  # spec's grant).
  def build(author: AUTHOR)
    events = []
    messages = [{ "role" => "system", "content" => "You are chi." }]
    turns(author).each do |turn_events, turn_messages|
      events.concat(turn_events)
      messages.concat(turn_messages)
    end
    events = JSON.parse(JSON.generate(events))
    events.each_with_index { |event, index| event["event_seq"] = index + 1 }
    { events: events, messages: JSON.parse(JSON.generate(messages)) }
  end

  # The Bridge's frame for +event+ (SSEWriter#write_frame's bytes).
  def frame(event)
    "id: #{event["event_seq"]}-#{EPOCH}\r\nevent: #{event["type"]}\r\ndata: #{JSON.generate(event)}\r\n\r\n"
  end

  # The bytes a stream from +cursor+ (a from_seq) reads: the frames after it.
  def bytes(events, cursor: 0) = events.select { |event| event["event_seq"] > cursor }.sum("") { |event| frame(event) }

  # Frame-level noise a stream also reads: pings, a type chi web never
  # names, a frame that isn't JSON (a mid-turn gap), a Bridge reset mid-turn.
  def noisy_bytes(events)
    out = +""
    events.each_with_index do |event, index|
      out << frame(event)
      out << ": ping\r\n\r\n" if (index % 5).zero?
      out << "id: 0-#{EPOCH}\r\nevent: brand_new\r\ndata: {\"type\":\"brand_new\",\"text\":\"leak\"}\r\n\r\n" if index == 3
      out << "id: 0-#{EPOCH}\r\ndata: {\"type\":\"generation_chunk\",\"text\":\"-----BEGIN\r\n\r\n" if event["text"] == "Starting."
      out << "id: 0-#{EPOCH}\r\nevent: reset\r\ndata: {\"type\":\"reset\"}\r\n\r\n" if event["text"] == "Checking a."
    end
    out
  end

  # A shared scenario's events and messages; a file tool's start gets the
  # file's ref (ToolRowFields' +ref+, which a live call carries and the
  # scenarios leave out), as the messages' tool call names it.
  def scenario(name)
    data = JSON.parse(File.read(File.join(SCENARIO_DIR, "#{name}.json")))
    events = data["events"].map do |event|
      path = event["type"] == "tool_call_started" && event["tool"] == "read" && event["params"].to_s[/\Apath="([^"]+)"\z/, 1]
      path ? event.merge("ref" => { "kind" => "file", "path" => File.join(CWD, path) }) : event
    end
    [events, data["messages"].reject { |message| message["role"] == "system" && message["kind"].nil? }]
  end

  def started(id, prompt, author: nil, client: "web:me", **extra)
    { type: "turn_started", prompt: prompt, turn_id: id, at: AT, origin: { client_id: client, **(author ? { author: author } : {}) },
      **(author ? { author: author } : {}), **extra }
  end

  def chunk(iteration, text) = { type: "generation_chunk", iteration: iteration, text: text, thinking: "" }
  def gen(iteration) = { type: "generation_started", iteration: iteration }
  def done(iteration) = { type: "generation_completed", iteration: iteration, speed: { decode_tps: 41.5, source: "server" } }
  def completed(id) = { type: "turn_completed", turn_id: id, duration_ms: 2400 }
  def user(text, id, **extra) = { role: "user", content: text, turn_id: id, at: AT, **extra }
  def model(text, **extra) = { role: "model", content: text, **extra }

  def read_call(iteration, index, path)
    [{ type: "tool_call_started", iteration: iteration, call_index: index, tool: "read", params: "path=\"#{path}\"",
       tool_id: "r#{iteration}#{index}", ref: { kind: "file", path: File.join(CWD, path) } },
     { type: "tool_call_completed", iteration: iteration, call_index: index, tool: "read", tool_id: "r#{iteration}#{index}",
       output: "[read]\nTOOL-OUTPUT", activity: { tool: "read", status: "ok", params: "path=\"#{path}\"" } }]
  end

  def read_messages(text, path, id)
    [model(text, tool_calls: [{ id: id, name: "read", arguments: JSON.generate(path: path) }]),
     { role: "tool_response", content: "[read]\nTOOL-OUTPUT", tool_call_id: id, tool_ids: ["r#{id}"] }]
  end

  def turns(author)
    pair_events, pair_messages = scenario("pair_participant")
    pair_events = JSON.parse(JSON.generate(pair_events).gsub("p:abc", author))
    pair_messages = JSON.parse(JSON.generate(pair_messages).gsub("p:abc", author))
    [
      [[{ type: "context_status", usage: { estimated_pct: 4.2, estimated_used_tokens: 420 }, status: "MODEL-FACING" }], []],
      scenario("tools_answer"),
      key_over_chunks,
      scenario("question"),
      key_over_texts,
      queue(author),
      scenario("merged_input"),
      restarted_step,
      scenario("canceled_steps"),
      unclosed_key_canceled,
      [pair_events, pair_messages],
      secret_and_long_line,
      begin_split,
      scenario("failed_steps")
    ]
  end

  def key_over_chunks
    id = "turn-key-chunks"
    parts = ["Here:\n-----BEGIN RSA PRIVATE KEY-----\nQUJD", "REstd\nQUJD\n", "-----END RSA PRIVATE KEY-----\nafter\n"]
    [[started(id, "show me a key"), gen(1), *parts.map { |part| chunk(1, part) }, done(1), completed(id)],
     [user("show me a key", id), model(parts.join)]]
  end

  def key_over_texts
    id = "turn-key-texts"
    first = "Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3Bl"
    second = "nNzaC1rZXk\n-----END OPENSSH PRIVATE KEY-----\ndone\n"
    [[started(id, "and another"), gen(1), chunk(1, first), *read_call(1, 0, "docs/plan.md"), done(1),
      gen(2), chunk(2, second), done(2), completed(id)],
     [user("and another", id), *read_messages(first, "docs/plan.md", "k1"), model(second)]]
  end

  # The viewer queues a turn and another person one; the other takes theirs
  # back; the viewer's runs.
  def queue(author)
    id = "turn-queued"
    own = { type: "turn_enqueued", enqueued_id: "e-own", client_id: "participant:abc", prompt: "my queued ask", author: author,
            delivery: "queue" }
    other = { type: "turn_enqueued", enqueued_id: "e-other", client_id: "participant:zzz", prompt: "THEIR-PROMPT",
              author: "p:zzz", delivery: "queue" }
    [[own, other, { type: "turn_dequeued", enqueued_id: "e-other", client_id: "participant:zzz" },
      { type: "turn_dequeued", enqueued_id: "e-own", client_id: "participant:abc" },
      started(id, "my queued ask", author: author, client: "participant:abc", author_name: "Ana", participant_mode: "pair"),
      gen(1), chunk(1, "On it.\n"), done(1), completed(id)],
     [user("my queued ask", id, author: author, author_name: "Ana", participant_mode: "pair"), model("On it.\n")]]
  end

  def restarted_step
    id = "turn-restart"
    [[started(id, "try again"), gen(1), chunk(1, "void words"), { type: "generation_retrying", iteration: 1, restarted: true },
      chunk(1, "Fresh answer.\n"), done(1), completed(id)],
     [user("try again", id), model("Fresh answer.\n")]]
  end

  def unclosed_key_canceled
    id = "turn-key-open"
    text = "Begin:\n-----BEGIN EC PRIVATE KEY-----\nMHQC\n"
    [[started(id, "one more key"), gen(1), chunk(1, text), { type: "turn_canceled", turn_id: id, duration_ms: 900 }],
     [user("one more key", id), model(text)]]
  end

  def secret_and_long_line
    id = "turn-long"
    # 1700 characters with no space: past MAX_HELD * 4 at the second piece.
    long = "#{"x" * 1700} tail\n"
    parts = ["token ghp_ABCDEFGHIJ", "KLMNOPQRSTUVWXYZ0123 done\n", long[0, 900], long[900, 800], long[1700..]]
    [[started(id, "a long one"), gen(1), *parts.map { |part| chunk(1, part) }, done(1), completed(id)],
     [user("a long one", id), model(parts.join)]]
  end

  # A BEGIN line cut over two chunks (a stream joining between them never
  # sees it whole).
  def begin_split
    id = "turn-begin-split"
    parts = ["Key: -----BEGIN PGP PRIV", "ATE KEY BLOCK-----\nKEYBODY\n-----END PGP PRIVATE KEY BLOCK-----\nend\n"]
    [[started(id, "pgp please"), gen(1), *parts.map { |part| chunk(1, part) }, done(1), completed(id)],
     [user("pgp please", id), model(parts.join)]]
  end
end
