# frozen_string_literal: true

require "time" # Time.iso8601
require "uri"

require_relative "../analytics_file"
require_relative "../bridge/turn_accumulator"
require_relative "../bridge/turn_drawings"
require_relative "../answer_refs"
require_relative "../answer_tail"
require_relative "../objectives"
require_relative "../output_formatter"
require_relative "../question_asked"
require_relative "../guardrails/approvals"
require_relative "../llm_context_forms"
require_relative "../llm_context_refs"
require_relative "../working_set_part"
require_relative "../session_bundles"
require_relative "../session_command_catalog"
require_relative "../session_inbox"
require_relative "../session_messages"
require_relative "../session_metrics"
require_relative "../session_setting"
require_relative "../system_one/log"
require_relative "../toolkit"
require_relative "viewer"

module Samagotchi
  module Web
    # What a session's show is read from, the same for the owner's and a
    # participant's (SessionShow#show_reads): the session file, a live
    # worker's turn snapshot and state snapshot (both nil without one), the
    # messages shown (the snapshot's, else the file's) and the stream cursor
    # the page goes on from (+event_seq+, and the snapshot's +event_id+
    # `<seq>-<epoch>`), how the snapshot read went (+live_read+: "ok",
    # "failed" or "none") and how long it took (+snapshot_ms+). Each
    # assembler makes its own payload from it.
    ShowReads = Data.define(:id, :session, :turn_snapshot, :state, :event_seq, :event_id, :raw_messages, :live_read, :snapshot_ms) do
      # The turn in progress, as the worker's snapshot has it (nil: none).
      def current_turn = turn_snapshot && turn_snapshot["current_turn"]

      def current_turn_id
        turn = current_turn
        turn.is_a?(Hash) ? turn["turn_id"] : nil
      end
    end

    # GET /api/sessions/:id, the page's session read, and its light re-reads
    # (?cards=1, ?tail=1, ?timing=1; ?brief=1 is SessionAccessRoutes'
    # handle_brief_read), GET /api/sessions/:id/output, and the timing
    # payload they carry. Included in App: its ROUTES name the handlers, and
    # its helpers (json_response, error_response, bridge_get_json,
    # session_owner, session_to_json, …) and ivars (@manager,
    # @session_class, @state_dir, @markdown_renderer) answer. A participant's
    # read goes to ParticipantAccess (participant_show). See
    # docs/architecture.md (chi web's routes) and docs/internals/working-set.md.
    module SessionShow
      # A waiting message's +delivery+ while no worker runs its session: the
      # page's badge says it runs when the session starts again (turn_html.js
      # QUEUED_BADGES). The page's alone: no sender names it (Delivery).
      NEXT_START = "next_start"
      # A failed snapshot read that took this many seconds is the last ask: a
      # worker that just took that long (a frozen one: the whole 30 s
      # timeout) won't answer the next one either. A quicker failure (a 500,
      # a refused connect) may be over, so event_seq is still asked for.
      SLOW_FAILURE_SECONDS = 5
      # A full read that took this long is logged at info (#log_slow_show).
      SLOW_SHOW_MS = 500

      private

      def handle_show(req, id)
        return participant_show_read(req, id) if principal(req).grant

        # The page's light re-reads: never the whole conversation.
        return handle_cards_read(id) if req.GET["cards"] == "1"
        return handle_tail_read(req, id) if req.GET["tail"] == "1"
        return handle_timing_read(id) if req.GET["timing"] == "1"
        return handle_brief_read(id) if req.GET["brief"] == "1"

        started = snapshot_clock
        session = @session_class.load(id, state_dir: default_state_dir)
        # A tab opened at a chi scratch session's id: its terminal's alone.
        # (The light re-reads come after a full read only.)
        return scratch_refused(id) if session.scratch

        reads = show_reads(id, session)
        owner_show(req, reads).tap { |response| log_slow_show(reads, response, ms_since(started)) }
      end

      # One info record for a full read that took SLOW_SHOW_MS or more: the
      # whole, the worker's snapshot read and the rest (the file, the
      # payload and its JSON), the answer's bytes and whether a turn runs.
      # The page's side of a slow open is `open_slow` (PushRoutes).
      def log_slow_show(reads, response, took)
        return if took < SLOW_SHOW_MS

        Log.info(:web, "show_slow", sid: reads.id, ms: took, snapshot_ms: reads.snapshot_ms, rest_ms: took - reads.snapshot_ms,
                                    bytes: response[1]["Content-Length"].to_i, running: !reads.current_turn.nil?)
      end

      def ms_since(started) = ((snapshot_clock - started) * 1000).round

      # The reads a session's show is made of, whoever it is for (ShowReads).
      # Read-only preview: selecting a session never spawns a worker.
      # The worker is woken only on POST /turn (handle_turn) via
      # SessionManager.resume_session + write_turn_input. This avoids
      # replaying last_prompt and spamming workers on preview scrub.
      # event_seq is nil when no live bridge, so the frontend stays
      # silent until the first Send.
      #
      # A live worker's snapshot is the truth (the session file lags its
      # Engine): the messages, the turn in progress and the prompts queued
      # behind it, all at one event_seq the client streams on from.
      # @return [ShowReads]
      def show_reads(id, session)
        started = snapshot_clock
        live, live_read, slow = live_snapshot(id)
        snapshot_ms = ms_since(started)
        turn_snapshot = live && live["snapshot"]
        state = live && live["session_state_snapshot"]
        ShowReads.new(
          id: id, session: session, turn_snapshot: turn_snapshot, state: state,
          # nil after a slow failure (SLOW_FAILURE_SECONDS): the page then
          # streams from its next read (the session's next hub event) or a send.
          event_seq: slow ? nil : live_or_saved(state, "event_seq") { bridge_event_seq(id) },
          # The stream cursor `<seq>-<epoch>`: a later worker resets it
          # instead of taking the seq as its own. Only the snapshot has it.
          event_id: turn_snapshot && turn_snapshot["event_id"],
          raw_messages: live_or_saved_messages(turn_snapshot, session),
          live_read: live_read,
          snapshot_ms: snapshot_ms
        )
      end

      # The live worker's turn snapshot and what its read did: [snapshot,
      # live_read, slow] — "ok" when a snapshot came, "none" when no worker owns the
      # session, "failed" when a live worker's Bridge answered with none. One
      # GET of the Bridge, never two: a worker that is busy is hit once, not
      # twice. The page's stage_missing.js reads live_read, so a running session
      # whose stage shows no turn (this read had no current_turn, and so no
      # replay and no stream cursor) is not mistaken for one whose stream
      # replayed the turn's end. A failed read logs, at debug level, the why from
      # that same request (no reply: a refused connect, a timeout, a cut reply;
      # 200 with no JSON body; another status) and the elapsed ms. +slow+: it
      # failed after SLOW_FAILURE_SECONDS or more, so nothing else is asked.
      # @return [Array(Hash, String, Boolean)]
      def live_snapshot(id)
        return [nil, "none", false] unless bridge_client(id)

        started = snapshot_clock
        status, body = bridge_get(id, "snapshot")
        live = status == 200 && body.is_a?(Hash) ? body : nil
        return [live, "ok", false] if live

        elapsed = snapshot_clock - started
        ms = (elapsed * 1000).round
        why = if status.nil?
                "no reply"
              elsif status == 200
                "no snapshot in the answer"
              else
                "status #{status}"
              end
        Log.debug(:web, "live_snapshot_failed", sid: id, why: why, ms: ms)
        [nil, "failed", elapsed >= SLOW_FAILURE_SECONDS]
      end

      # Seconds on the clock a read is timed by (specs drive it).
      def snapshot_clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # Every finished turn of +reads+ drawn from a line (a real one, else
      # one made from its messages, #drawn_lines): its items are stamped,
      # and its drawing goes in turn_drawings. The running turn has none yet.
      def show_drawn_lines(reads, timing:, entries:)
        drawn_lines(reads.id, reads.raw_messages, timing: timing, entries: entries, cwd: reads.session.working_directory,
                                                  skip_turn_id: reads.current_turn_id)
      end

      # The owner's show of +reads+: the whole page's read (its cards,
      # history, commands, recap, timing and question too).
      def owner_show(req, reads)
        id = reads.id
        session = reads.session
        turn_snapshot = reads.turn_snapshot
        raw_messages = reads.raw_messages
        bundles = SessionBundles.of(session)
        owner = session_owner(id)
        pending = shown_pending_question(session, turn_snapshot, owner)
        # What the worker's server said it served for that model (after a turn);
        # without a worker, what the session's analytics.json last saved.
        persisted = reads.state ? nil : read_analytics(id)
        session_json = shown_session_json(session, reads.state, owner, persisted)
        timing = timing_payload(id, live_metrics: reads.state && reads.state["metrics"], persisted: persisted)
        raw_cards = live_or_saved(turn_snapshot, "cards") { saved_cards(id, messages: raw_messages) }
        drawn = show_drawn_lines(reads, timing: timing, entries: raw_cards)
        forms = show_forms(reads)
        queued = queued_prompts(reads)
        messages = messages_for_display(raw_messages, cwd: session.working_directory, drawings: drawn, forms: forms)
        json_response(200, {
          session: session_json,
          history: read_history(id),
          messages: messages,
          **turn_drawings_field(drawn, messages),
          failed_turn: failed_turn_for(session, raw_messages),
          # Without its parts: +replay+ has them as events, and the page
          # draws those (the turn's text and tool outputs, once).
          current_turn: reads.current_turn&.except("parts"),
          # What the live snapshot read gave: "ok", "none" (no live worker) or
          # "failed" (a live worker answered with no snapshot): the page's
          # stage_missing.js tells a turn that never reached the stage from one
          # whose stream replayed its end (docs/internals/bridge.md, The show).
          live_read: reads.live_read,
          # The page's join: the turn in progress and the queue behind it as
          # the live events that draw them (TurnAccumulator.join_events, one
          # unfold, here: any worker's snapshot works).
          replay: replay_events_for(turn_snapshot, timing, queued),
          queued: queued,
          # Commands waiting for the running turn's or shell command's end (their bubbles).
          queued_commands: snapshot_list(turn_snapshot, "queued_commands"),
          # The shell command (`!cmd`) that runs now.
          running_command: turn_snapshot && turn_snapshot["running_command"],
          recap: turn_snapshot && turn_snapshot["recap"],
          saved_recap: saved_recap_for(id, session, turn_snapshot),
          continue_offer: turn_snapshot && turn_snapshot["continue_offer"],
          guardrail_warning: turn_snapshot && turn_snapshot["guardrail_warning"],
          plugin_warning: turn_snapshot && turn_snapshot["plugin_warning"],
          # Plugins' slow setup still running (chi.init): the page's init row.
          init_tasks: snapshot_list(turn_snapshot, "init_tasks"),
          cards: cards_for_display(raw_cards, cwd: session.working_directory),
          # The composer's / autocomplete; the built-ins until a worker
          # names its plugins' too, with the words of the bundles that
          # are out of the session.
          commands: turn_snapshot&.fetch("commands", nil) || SessionCommandCatalog.idle_listing(bundles),
          # The bundles that are out of the session: the page draws no block
          # of theirs. GET …/context says it again, after a load.
          out_bundles: bundles.out,
          markdown_warning: @markdown_renderer.warning,
          markdown_tip: @markdown_renderer.tip,
          **viewer_capabilities(req),
          # Who looks and what they may do (Viewer), as <body> says it at boot.
          viewer: Viewer.for(principal(req)).to_h,
          pending_question: pending,
          last_event_seq: reads.event_seq,
          last_event_id: reads.event_id,
          timing: timing,
          **objectives_field(id, raw_messages, turn_snapshot),
          **edits_field(forms)
        })
      end

      # What the page's Model's view draws in place of each edited part and
      # the chip's numbers (LLMContextForms, messages-edit P4b), under the
      # strategy the session's llm_context summary names (the working set's
      # and the list's source, #working_set_source): no worker is woken. An
      # empty one when it fails: the history then carries its refs and no
      # edit data.
      def show_forms(reads)
        live = reads.state && { "session_state_snapshot" => reads.state }
        source = working_set_source(live, reads.session)
        LLMContextForms.build(reads.raw_messages, strategy: source.strategy, cwd: source.cwd)
      rescue StandardError => e
        Log.debug(:web, "show_forms_failed", sid: reads.id, error: e.class.name)
        LLMContextForms.empty
      end

      # The chip's numbers, only for a session with something to list.
      def edits_field(forms)
        forms.empty? ? {} : { edits: forms.summary }
      end

      # The session's list (the page's strip), and no key with no list: a
      # session without one reads as it always did.
      def objectives_field(id, messages, live)
        view = live_key_or_saved(live, "objectives") { Samagotchi::Objectives.view(id, messages, state_dir: default_state_dir) }
        view ? { objectives: view } : {}
      end

      # The messages that wait: the ones the worker's snapshot names whose
      # input file is gone (a turn takes them), then the files that wait on
      # disk (SessionInbox.waiting_inputs), which a stop, a crash or a new
      # worker that didn't take them yet leaves unnamed. An id in both is the
      # snapshot's entry. The files are read after the snapshot (+reads+ has
      # it): one still there wasn't taken when the snapshot was made, so no
      # message is drawn both as waiting and as a turn. Not among them: a
      # session command's line (it runs as a command) and a message an
      # earlier worker took (the next one drops it).
      # @return [Array<Hash>] string keys (the snapshot's) or symbol keys
      def queued_prompts(reads)
        named = snapshot_list(reads.turn_snapshot, "queued")
        dir = @session_class.session_dir(reads.id, state_dir: default_state_dir)
        waiting = Degrade.call(:web, "waiting_inputs_unreadable", fallback: []) { SessionInbox.waiting_inputs(dir) }
        return named if waiting.empty?

        by_id = named.to_h { |entry| [entry["enqueued_id"], entry] }
        on_disk = waiting.to_set { |entry| entry[:enqueued_id] }
        named.reject { |entry| on_disk.include?(entry["enqueued_id"]) } + waiting.filter_map do |entry|
          next by_id[entry[:enqueued_id]] if by_id.key?(entry[:enqueued_id])
          next if SessionCommandCatalog.builtin_registry.command?(entry[:prompt]) ||
                  SessionInbox.input_taken?(dir, reads.session, entry[:enqueued_id])

          reads.live_read == "none" ? entry.merge(delivery: NEXT_START) : entry
        end
      end

      # The live events a joining page replays (`replay`): the worker's
      # +turn_snapshot+'s turn and commands, the turn's start from +timing+'s
      # active_turn, and the messages that wait (+queued+: #queued_prompts,
      # also without a worker); [] with nothing.
      def replay_events_for(turn_snapshot, timing, queued)
        wire = Bridge::TurnAccumulator.from_wire((turn_snapshot || {}).slice("current_turn", "queued_commands", "running_command"))
        active = timing[:active_turn]
        Bridge::TurnAccumulator.join_events(current_turn: wire[:current_turn], queued: Bridge::TurnAccumulator.from_wire(queued),
                                            queued_commands: wire[:queued_commands], running_command: wire[:running_command],
                                            started_at: active.is_a?(Hash) ? active["started_at"] : nil)
      end

      # The lines the show draws +messages+' turns from (the live snapshot's
      # messages, else the file's), one per finished turn:
      # Bridge::TurnDrawings.cover over the session's file (.read, cached by
      # its size and mtime), the turns no line covers made from their
      # messages with the show's +timing+ records and CardStore +entries+.
      # A file that can't be read gives no lines: every turn is made. Should
      # the cover itself fail, no turn has a line: the page draws each item
      # as a plain row (turn_block.js, the fallback).
      def drawn_lines(id, messages, timing:, entries:, cwd:, skip_turn_id:)
        dir = @session_class.session_dir(id, state_dir: default_state_dir)
        lines = Degrade.call(:web, "turn_drawings_unreadable", fallback: []) { Bridge::TurnDrawings.read(dir) }
        Degrade.call(:web, "turn_drawings_uncovered", fallback: []) do
          Bridge::TurnDrawings.cover(lines, messages, timing: timing, entries: entries, skip_turn_id: skip_turn_id,
                                                      session_id: id, cwd: cwd)
        end
      end

      # {turn_drawings: {turn_id => {events:, end:}}} for the stamped turns
      # (chi web's one unfold of a drawing, its cards too); nothing without
      # one.
      def turn_drawings_field(lines, messages)
        stamped = messages.to_set { |item| item[:drawn] }
        shown = lines.select { |line| stamped.include?(line.turn_id) }
        return {} if shown.empty?

        { turn_drawings: shown.to_h do |line|
          turn = Bridge::TurnAccumulator.from_wire(line.drawing)
          [line.turn_id, { events: Bridge::TurnAccumulator.replay_events(turn, cards: true), end: line.end }]
        end }
      end

      # A list in the worker's turn +snapshot+ (queued prompts, commands,
      # init tasks); [] without a worker.
      def snapshot_list(snapshot, key) = Array(snapshot&.[](key))

      # A live worker's +key+ as its reading (+live+: a snapshot, a tail)
      # says it, nil included; without a worker (+live+ nil) the block's,
      # the server's own reading of the saved session. A nil value from a
      # worker is not a missing one (contrast SessionSetting#snapshot_value's
      # :or).
      def live_or_saved(live, key)
        live ? live[key] : yield
      end

      # The conversation: the messages of a live worker's turn +snapshot+,
      # whose JSON has string keys, as a session holds them
      # (SessionMessages.restore: the one place chi web converts them), else
      # (+snapshot+ nil) the saved session's.
      # @return [Array<Hash>] symbol keys
      def live_or_saved_messages(snapshot, session)
        snapshot ? restored_messages(snapshot["messages"]) : session.messages
      end

      # +wire+ (a Bridge answer's messages, string keys) with symbol keys.
      def restored_messages(wire) = SessionMessages.restore(Array(wire).grep(Hash))

      # Use the worker's value when its snapshot has the key (nil included);
      # a key missing from an older worker falls back to the saved session.
      def live_key_or_saved(live, key)
        return live[key] if live&.key?(key)

        yield
      end

      # The file's question only while a worker owns the session: one a
      # dead worker saved can't be answered (its turn is gone), nor a
      # one-shot's or an older chi's REPL's (they share nothing with the web).
      # A question of no turn's (the step-limit one, or a command's opened
      # before the running turn) is the snapshot's own.
      # Its refs (the asking reply's, QuestionAsked) are checked again.
      def shown_pending_question(session, turn_snapshot, owner)
        pending = if turn_snapshot
                    turn_snapshot.dig("current_turn", "pending_question") || turn_snapshot["pending_question"]
                  elsif owner&.worker?
                    session.pending_question&.to_h
                  end
        with_question_refs(pending, cwd: session.working_directory)
      end

      # A pending question (a snapshot's, the session file's or a saved
      # card's) with its refs checked again, under a question's caps
      # (QuestionAsked): a stored file is never trusted, and what isn't
      # valid any more is dropped. The question as it was without refs.
      def with_question_refs(pending, cwd:)
        return pending unless pending.is_a?(Hash)

        key = [:refs, "refs"].find { |name| pending.key?(name) } or return pending
        refs = Samagotchi::AnswerRefs.for_display(pending[key], cwd: cwd, max_refs: Samagotchi::QuestionAsked::MAX_REFS,
                                                                max_bytes: Samagotchi::QuestionAsked::MAX_BYTES)
        refs.empty? ? pending.except(key) : pending.merge(key => refs)
      end

      # The id a served session (main:served) last ran on, for a session no
      # worker runs: its last turn record's model_ref ("main:<id>",
      # analytics.json) when that names the served ref's host; nil otherwise.
      def saved_model_served(session, persisted)
        Degrade.call(:web, "model_served_unreadable") do
          registry = host_registry
          model = session.model_name.to_s
          next nil if !persisted.is_a?(Hash) || model.empty? || !registry.served?(model)

          ref = Array(persisted["turn_records"]).reverse_each.map { |r| r.is_a?(Hash) ? r["model_ref"].to_s : "" }.find { |r| !r.empty? }
          prefix = "#{registry.served_entry(model).name}:"
          id = ref&.start_with?(prefix) ? ref.delete_prefix(prefix) : nil
          id unless id.nil? || id.empty? || ServedRef.word?(id)
        end
      end

      # The session file's prompt parts as the wire has them ([] for a file
      # without the field).
      def saved_prompt_parts(session) = Array(session.prompt_parts).map(&:to_h)

      # The full show's session part: the file's, with what a live worker's
      # state +snapshot+ knows first (its model, status, served model,
      # prompt notes and chips); without one, the served model from
      # +persisted+ (analytics.json). Sets a worker's model on +session+:
      # a /model in the worker changes it before the file catches up.
      def shown_session_json(session, snapshot, owner, persisted)
        saved_model = session.model_name
        saved_alias = session.model_alias
        session.model_name = snapshot["model_name"] if snapshot && !snapshot["model_name"].to_s.empty?
        session_json = session_to_json(session, status: displayed_status(session, snapshot, owner: owner), owner: owner)
        if snapshot
          model_alias = snapshot.key?("model_alias") ? snapshot["model_alias"] : (saved_alias if session.model_name == saved_model)
          session_json = session_json.merge(model_alias: model_alias)
          session_json = session_json.merge(served_model: snapshot["served_model"], served_model_for: snapshot["served_model_for"],
                                            served_expected_by: snapshot["served_expected_by"])
          # A served model's id now; an older worker's snapshot has none.
          session_json = session_json.merge(model_served: snapshot["model_served"]) if snapshot["model_served"]
          # The model notes its prompt carries now (a /model there changes them).
          session_json = session_json.merge(prompt_notes: snapshot["prompt_notes"]) if snapshot["prompt_notes"].is_a?(Array)
          # And the sizes of its parts (the head view's "From the start"); an
          # older worker's snapshot has none: the file's, [] for an older file.
          session_json = session_json.merge(prompt_parts: snapshot["prompt_parts"].is_a?(Array) ? snapshot["prompt_parts"] : saved_prompt_parts(session))
          # The newest context estimate the worker has (a turn in flight: the
          # last request's), so a page opened mid-turn shows the percent at
          # once. Owner show only: a participant's show is ParticipantShow's
          # allowlist. A snapshot without the key (an older worker) sends
          # nothing, so its page reads as it always did.
          session_json = session_json.merge(context_status: snapshot["context_status"]) if snapshot.key?("context_status")
        else
          session_json = session_json.merge(saved_served_model(session, persisted), prompt_parts: saved_prompt_parts(session))
          served_id = saved_model_served(session, persisted)
          session_json = session_json.merge(model_served: served_id) if served_id
        end
        # The per-session settings' chips (the info bar's ⚙ chip: llm ctx, think
        # and reasoning; the tools chip): the worker's, else worked out here from the
        # session file (SessionSetting#snapshot_value, #saved_summary).
        SessionSetting::ALL.each do |setting|
          chip = setting.snapshot_value(snapshot) { setting.saved_summary(session, registry: host_registry) }
          session_json = session_json.merge(setting.key => chip)
        end
        # The 🧰 chip reads the session's toolkit against config's default:
        # on it, the chip is 🧰 alone (a toolkit summary is nil on full only).
        session_json.merge(toolkit_default: Toolkit.configured.name)
      end

      # ?cards=1: the page's re-read when a card arrives, for its rendered
      # body (the stream carries the card's plain text only). The worker's
      # cards from its light GET tail, else the saved ones; the session file
      # is only stat'ed (the 404), never parsed.
      def handle_cards_read(id)
        return session_not_found(id) unless session_exists?(id)

        tail = live_tail(id)
        json_response(200, { cards: cards_for_display(live_or_saved(tail, "cards") { saved_cards(id) }) })
      end

      # ?tail=1: the page's re-read at the end of a turn wants the final
      # answer's rendered markdown, the status and the timing, not the whole
      # history again (nor a render of every earlier answer). Live: the
      # worker's GET tail alone (no session file read); else the file. The
      # session part is what the page reads of it (id, status, used memory
      # names, prompt notes and parts, and the live worker's thinking
      # summary when known). ?turn_id=: that turn's answer (a queued
      # turn's page re-reads after the next one started). The timing's records
      # are the newest turn's (#recent_timing), which the page merges by id
      # (the page still sends ?recent=1, which is accepted and not needed).
      def handle_tail_read(req, id)
        return session_not_found(id) unless session_exists?(id)

        turn_id = req.GET["turn_id"].to_s.strip
        turn_id = nil if turn_id.empty?
        tail = live_tail(id, turn_id: turn_id)
        state = tail && tail["session_state_snapshot"]
        state = nil unless state.is_a?(Hash)
        if state
          status, used, notes, parts = state.values_at("status", "used_memory_names", "prompt_notes", "prompt_parts")
          answer = tail["answer"]
          cwd = tail_working_directory(id, tail, answer)
          answer = without_file_refs(answer) unless cwd
          messages = last_assistant_for_display([answer].compact, cwd: cwd)
          refs = tail["refs"]
        else
          session = @session_class.load(id, state_dir: default_state_dir)
          status = displayed_status(session)
          used = session.used_memory_names
          notes = session.prompt_notes.map(&:to_h)
          parts = saved_prompt_parts(session)
          messages = last_assistant_for_display(session.messages, turn_id: turn_id, cwd: session.working_directory)
          refs = saved_turn_refs(session, turn_id)
        end
        session_json = { id: id, status: status, used_memory_names: Array(used), prompt_notes: Array(notes) }
        # A live worker's state without the key (an older worker) leaves it out:
        # unknown, not none, so the page keeps the parts it has. No file read.
        session_json[:prompt_parts] = parts if parts.is_a?(Array)
        session_json[:thinking] = state["thinking"] if state && state["thinking"].is_a?(Hash)
        live_metrics = state && state["metrics"]
        timing = recent_timing(id, live_metrics)
        json_response(200, {
          tail: true,
          session: session_json,
          messages: messages,
          # The refs of the turn's opening and answer (messages-edit P4b): the
          # page stamps them on the bubbles it drew live. An older worker's
          # tail has none: the key is left out.
          **(refs.is_a?(Hash) ? { refs: refs.slice("opening", "answer", :opening, :answer) } : {}),
          markdown_warning: @markdown_renderer.warning,
          markdown_tip: @markdown_renderer.tip,
          **viewer_capabilities(req),
          timing: timing
        })
      end

      # The saved session's turn refs (LLMContextRefs.tail_refs), nil without.
      def saved_turn_refs(session, turn_id)
        LLMContextRefs.tail_refs(session.messages, turn_id)[:refs]
      end

      # The folder the live tail's answer's file refs must stay under: the
      # worker's (its tail's working_directory), else the hub's session list
      # entry's (a worker from before the field, or read through its
      # snapshot), else, only when the answer has refs to check, the session
      # file's, as the full read takes it. nil when none is known: the
      # caller drops the file refs rather than show them unchecked.
      # @return [String, nil]
      def tail_working_directory(id, tail, answer)
        known = ->(dir) { dir.is_a?(String) && !dir.empty? }
        cwd = tail["working_directory"]
        cwd = @hub&.working_directory(id) unless known.call(cwd)
        return cwd if known.call(cwd)
        return nil unless answer.is_a?(Hash) && answer[AnswerRefs::KEY]

        cwd = @session_class.load(id, state_dir: default_state_dir).working_directory
        known.call(cwd) ? cwd : nil
      rescue ArgumentError, KeyError, SystemCallError
        nil
      end

      # ?timing=1: the whole timing (every record, analytics.json merged with
      # the live ones) and turn_count, when the page's merge comes up short.
      # The worker's GET state, never its messages.
      def handle_timing_read(id)
        return session_not_found(id) unless session_exists?(id)

        state = bridge_get_json(id, "state")
        json_response(200, { timing: timing_payload(id, live_metrics: state && state["session_state_snapshot"]&.fetch("metrics", nil)) })
      end

      def session_exists?(id)
        @session_class.exist?(id, state_dir: default_state_dir)
      rescue ArgumentError
        false
      end

      # The worker's light read (Bridge GET tail): {"session_state_snapshot",
      # "working_directory", "answer", "cards", "event_seq", "event_id"}. A
      # worker from before the route answers 404 not_found: its GET snapshot,
      # in the same shape (the answer by AnswerTail; no working_directory). Either's answer has symbol keys, as a session
      # holds a message (SessionMessages.symbolize). Anything else (no worker, a refused connect, a
      # 500, a timeout) is nil: the caller reads the disk, with no second
      # try at a worker that failed once.
      # @return [Hash, nil]
      def live_tail(id, turn_id: nil)
        status, body = bridge_get(id, turn_id ? "tail?turn_id=#{URI.encode_www_form_component(turn_id)}" : "tail")
        if status == 200 && body.is_a?(Hash)
          answer = body["answer"]
          return body.merge("answer" => answer.is_a?(Hash) ? SessionMessages.symbolize(answer) : nil)
        end
        return nil unless status == 404 && body.is_a?(Hash) && body["error"] == "not_found"

        status, live = bridge_get(id, "snapshot")
        return nil unless status == 200 && live.is_a?(Hash) && live["snapshot"].is_a?(Hash)

        snap = live["snapshot"]
        { "session_state_snapshot" => live["session_state_snapshot"],
          "answer" => AnswerTail.find(restored_messages(snap["messages"]), turn_id: turn_id),
          "cards" => snap["cards"], "event_seq" => snap["event_seq"], "event_id" => snap["event_id"] }
      end

      def handle_output(req, id)
        # Query ?since= may be an ISO8601 time or numeric mtime; we treat it as Time parse.
        since_param = req.GET["since"]
        since_time = parse_since(since_param)
        session = @session_class.load(id, state_dir: default_state_dir)
        raw = @manager.read_responses(id, since_time: since_time, state_dir: @state_dir)
        # Strip wire tokens server-side so the client never sees <|tool_call> etc.
        rendered = raw.map { |chunk| OutputFormatter.strip(chunk) }.reject(&:empty?)
        json_response(200, { session_id: session.id, output: rendered })
      end

      # The whole timing: analytics.json's records merged with a live
      # worker's (by id), and turn_count, the finished turns (#turn_count).
      # +persisted+: the session's analytics.json when the caller read it.
      def timing_payload(session_id, live_metrics: nil, persisted: nil)
        persisted ||= read_analytics(session_id)
        live = live_metrics.is_a?(Hash)
        source = if live
                   persisted.merge(live_metrics).merge(
                     "started_at" => persisted["started_at"] || live_metrics["started_at"],
                     "turn_records" => merge_timing_records(without_running_turn(persisted["turn_records"], live_metrics),
                                                            live_metrics["turn_records"]),
                     "tool_records" => merge_timing_records(persisted["tool_records"], live_metrics["tool_records"])
                   )
                 else
                   persisted
                 end
        turns = Array(source["turn_records"])
        timing_from(source, turns, Array(source["tool_records"]), session_id: session_id, live: live,
                                                                 turn_count: (live && turn_count(live_metrics)) || turns.size)
      end

      # The timing a ?tail=1 read sends: a live worker's recent
      # records as its metrics hold them (the newest finished turn's and
      # the unsaved ones, the running turn's finished calls), no
      # analytics.json read; with no worker the disk's, trimmed to the
      # newest turn. turn_count tells the page whether its merge missed one
      # (it then reads ?timing=1).
      def recent_timing(session_id, live_metrics)
        if live_metrics.is_a?(Hash)
          count = turn_count(live_metrics)
          # A metrics hash without the count: the whole timing.
          return timing_payload(session_id, live_metrics: live_metrics) unless count

          turns = Array(live_metrics["turn_records"])
          tools = Array(live_metrics["tool_records"])
          # An older worker's metrics hold every record (before they held the
          # recent ones only, never more than LIVE_RECORDS_CAP turns).
          turns, tools = newest_turn_records(turns, tools, live_metrics["active_turn"]) if turns.size > SessionMetrics::LIVE_RECORDS_CAP
          return timing_from(live_metrics, turns, tools, session_id: session_id, live: true, turn_count: count)
        end

        persisted = read_analytics(session_id)
        all = Array(persisted["turn_records"])
        turns, tools = newest_turn_records(all, Array(persisted["tool_records"]), nil)
        timing_from(persisted, turns, tools, session_id: session_id, live: false, turn_count: all.size)
      end

      # The finished turns a live worker counts: its metrics' turns (the
      # loaded history, its own and the running one) less the running one.
      # @return [Integer, nil]
      def turn_count(metrics)
        turns = metrics["turns"]
        return nil unless turns.is_a?(Integer)

        [turns - (metrics["active_turn"] ? 1 : 0), 0].max
      end

      # The newest turn record and its tool records (and the running turn's
      # finished calls).
      def newest_turn_records(turns, tools, active_turn)
        kept = turns.last(1)
        ids = kept.filter_map { |r| r["id"] if r.is_a?(Hash) }
        ids << active_turn["id"] if active_turn.is_a?(Hash) && active_turn["id"]
        [kept, tools.select { |r| r.is_a?(Hash) && ids.include?(r["turn_id"]) }]
      end

      def timing_from(source, turn_records, tool_records, session_id:, live:, turn_count:)
        started_at = source["started_at"]
        last_activity_at = source["last_activity_at"]
        {
          started_at: started_at,
          last_activity_at: last_activity_at,
          session_duration_ms: session_duration_ms(started_at, last_activity_at, active: live),
          turn_records: turn_records,
          tool_records: system_one_labelled_records(session_id, tool_records),
          turn_count: turn_count,
          active_turn: source["active_turn"],
          active_tools: Array(source["active_tools"]),
          # The context last seen and the token sums, for the ctx meter
          # before the next turn streams (live over saved).
          context: source["context"],
          tokens: source["tokens"],
          # The tokens, cost and speeds per model (SessionMetrics'
          # model_segments; none with one model, or from an older file).
          model_segments: Array(source["model_segments"]),
          # The memory indexes the session's prompt holds (the ctx tooltip).
          memory_index: source["memory_index"],
          # The side requests (recap, /btw, ctx.ask_model), apart from the
          # tokens: the ctx tooltip's own line (nil without any).
          side: source["side"]
        }
      end

      # A saved analytics record knows the judgment id, not the later label:
      # the judgments log remains the source of truth across reloads.
      def system_one_labelled_records(session_id, records)
        ids = records.filter_map do |record|
          record.dig("guardrail", "judgment_id") if record.is_a?(Hash) && record["guardrail"].is_a?(Hash)
        end.to_h { |id| [id, true] }
        return records if ids.empty?

        log = SystemOne::Log.new(dir: Guardrails::Approvals.dir_for(default_state_dir))
        return records unless File.file?(log.path)

        labelled = log.entries.each_with_object({}) do |entry, result|
          next unless ids[entry["id"]] && entry["session_id"] == session_id && entry["decision"] == "auto" &&
                      entry["answer"] == "should_have_asked"

          result[entry["id"]] = true
        end
        return records if labelled.empty?

        records.map do |record|
          guardrail = record.is_a?(Hash) && record["guardrail"]
          judgment_id = guardrail.is_a?(Hash) && guardrail["judgment_id"]
          next record unless labelled[judgment_id]

          record.merge("guardrail" => guardrail.merge("should_have_asked" => true))
        end
      end

      def read_analytics(session_id)
        AnalyticsFile.read(@session_class.session_dir(session_id, state_dir: default_state_dir)) || {}
      end

      # The saved turn records without the one the live worker is running:
      # its turn checkpoint saves that turn's record so far as a killed
      # turn's (canceled, worker_stopped, SessionMetrics#persist's
      # running_turn), which is only true once the worker is gone.
      def without_running_turn(records, live_metrics)
        active = live_metrics["active_turn"]
        id = active.is_a?(Hash) ? active["id"] : nil
        return records if id.nil?

        Array(records).reject { |record| record.is_a?(Hash) && record["id"] == id }
      end

      def merge_timing_records(persisted, live)
        (Array(persisted) + Array(live)).each_with_object({}) do |record, records|
          next unless record.is_a?(Hash)

          id = record["id"]
          records[id] = record if id
        end.values
      end

      def session_duration_ms(started_at, last_activity_at, active:)
        started = Time.iso8601(started_at.to_s)
        finished = active ? Time.now : Time.iso8601(last_activity_at.to_s)
        [((finished - started) * 1000).round, 0].max
      rescue ArgumentError
        nil
      end
    end
  end
end
