# frozen_string_literal: true

require "json"
require_relative "participant_view"
require_relative "key_guard"
require_relative "viewer"
require_relative "session_summary"
require_relative "../bridge/turn_accumulator"
require_relative "../worker_link"
require_relative "../bridge_client"
require_relative "../participant_messages"
require_relative "../participant_view_store"
require_relative "../verify_anchor"
require_relative "../verify_fresh"
require_relative "capabilities"

module Samagotchi
  module Web
    # A participant's GET /api/sessions/:id, mixed into App: the main page's
    # session read in the owner's shape (SessionShow#owner_show's keys), made
    # from their audience's snapshot on the worker (the conversation, the
    # turn in progress, the replay, the queue: filtered there) and, without
    # one, their view on disk (ParticipantViewStore); each finished turn's
    # drawing event by event. What a
    # participant never gets is there empty or nil (history, commands, cards,
    # recap, the continue offer, the question, the warnings); the only keys
    # the owner's show lacks are +viewer+'s own and the verdicts' (+fresh_running+,
    # +session.verify_unavailable+). The light re-reads (?tail=1, ?timing=1,
    # ?cards=1) answer in the owner's shape too, filtered; ?brief=1 is what
    # SessionAccess::Remote#show reads with a participant's token.
    # See docs/internals/participants.md (What a participant sees).
    module ParticipantShow
      private

      def participant_show_read(req, id)
        return participant_show(id) if req.GET["brief"] == "1"
        return participant_cards_read(id) if req.GET["cards"] == "1"
        return participant_tail_read(req, id) if req.GET["tail"] == "1"
        return participant_timing_read(req, id) if req.GET["timing"] == "1"

        session = @session_class.load(id, state_dir: default_state_dir)
        participant_main_show(req, participant_reads(req, id, session))
      end

      # The reads a participant's main show is made of: their audience's
      # snapshot on the worker's Bridge (+audience+: items, state,
      # event_seq, event_id; nil without one) and the owner's state (the
      # metrics their usage and timing read), never the owner's snapshot.
      # Without the snapshot, their view on disk (+view+:
      # ParticipantViewStore, their grant's, never the query's; nil for
      # none), read only for the conversation: nothing live is made of it.
      # +live_read+: "ok", "none" (no worker), "no_audience" (a worker that
      # serves no participant audience: an older one) or "failed" (a worker
      # that serves it refused or failed the read: not ready in time, the
      # viewer struck out, an error).
      ParticipantReads = Data.define(:id, :session, :audience, :state, :live_read, :view)

      def participant_reads(req, id, session)
        link = worker_link(id)
        unless link.live?
          return ParticipantReads.new(id: id, session: session, audience: nil, state: nil, live_read: "none",
                                      view: participant_view(req, id))
        end

        state = bridge_get_json(id, "state")&.fetch("session_state_snapshot", nil)
        ref = principal(req).audience
        served = ref && link.audiences.key?(ref.name)
        status, body = served ? bridge_get(id, BridgeClient.audience_path(ref.name, "snapshot", viewer: ref.viewer)) : nil
        audience = status == 200 && body.is_a?(Hash) && body["state"].is_a?(Hash) ? body : nil
        live_read = if audience then "ok"
                    elsif served then "failed"
                    else "no_audience"
                    end
        ParticipantReads.new(id: id, session: session, audience: audience, state: state.is_a?(Hash) ? state : nil,
                             live_read: live_read, view: audience ? nil : participant_view(req, id))
      end

      # Their view on disk (ParticipantViewStore), by their grant.
      # @return [ParticipantViewStore::View, nil]
      def participant_view(req, id)
        ref = principal(req).audience or return nil
        ParticipantViewStore.read(Session.session_dir(id, state_dir: default_state_dir), ref.viewer)
      end

      # The owner's show's keys, a participant's values (the class comment):
      # the conversation, the running turn, the cursor, what the session
      # waits for and their own queue from their audience (one read, at its
      # cursor); without one, their view on disk's conversation. Their usage,
      # timing and model from the owner's state; each finished turn's
      # drawing from the session's files.
      def participant_main_show(req, reads)
        session = reads.session
        viewer = participant_viewer(req, session)
        fold = reads.audience ? reads.audience["state"] : {}
        current = fold["current_turn"]
        features = WorkerLink.live_features(session.id, state_dir: default_state_dir)
        timing = participant_timing(reads.id, live_metrics: reads.state && reads.state["metrics"])
        raw = visible_replies(session.messages)
        drawn = drawn_lines(reads.id, raw, timing: {}, entries: [], cwd: session.working_directory,
                                           skip_turn_id: current.is_a?(Hash) ? current["turn_id"] : nil)
        messages = with_reply_html(participant_messages(reads, drawn))
        queued = reads.audience ? Array(fold["queued"]) : nil
        json_response(200, {
          session: participant_session_json(reads, features, viewer, current),
          history: [],
          messages: messages,
          **participant_drawings_field(drawn, messages, viewer),
          failed_turn: nil,
          current_turn: current,
          live_read: reads.live_read,
          replay: participant_replay(fold),
          queued: queued || [],
          queued_commands: [],
          recap: nil,
          saved_recap: nil,
          continue_offer: nil,
          guardrail_warning: nil,
          plugin_warning: nil,
          init_tasks: [],
          cards: [],
          commands: [],
          # The owner's chi web's own setup notes: never a participant's.
          markdown_warning: nil,
          markdown_tip: nil,
          **participant_capabilities,
          viewer: participant_main_viewer(req, reads, queued: queued, viewer: viewer, waiting: fold["waiting"]),
          pending_question: nil,
          last_event_seq: reads.audience&.fetch("event_seq", nil),
          last_event_id: reads.audience&.fetch("event_id", nil),
          timing: timing,
          fresh_running: VerifyFresh.running(reads.id, state_dir: default_state_dir).map { |row| row[:of] }.uniq
        })
      end

      # The conversation: the audience's finished turns' items, else their
      # view on disk's (the worker's last write for them), else none; each
      # turn with a drawing stamped (#stamp_drawn_turns). Never the session
      # file's messages.
      def participant_messages(reads, drawn)
        items = reads.audience ? reads.audience["items"] : reads.view&.items
        stamp_drawn_turns(Array(items), drawn)
      end

      # The audience's items with each drawn turn's stamp (drawn: its turn
      # id), as MessageDisplay stamps the file's: a turn's opening (a
      # person's prompt, a note that opens it) and its steps, steers and
      # merged lines; a `!cmd`'s record or a note within no turn keeps none.
      def stamp_drawn_turns(items, lines)
        drawn = lines.to_set { |line| line.turn_id.to_s }
        turn = nil
        items.map do |item|
          role = item["role"]
          opens = (role == "user" && item["turn_id"] && !item["merged"]) || (role == "note" && item["turn_start"])
          turn = item["turn_id"].to_s if opens
          stamped = opens || %w[assistant steer empty_answer].include?(role) || (role == "user" && item["merged"])
          stamped && turn && drawn.include?(turn) ? item.merge("drawn" => turn) : item
        end
      end

      # The show's session: who it is (id, the participant title), its status
      # as a participant reads it (idle when a worker says running with no
      # turn), whether their live view answers and what the worker can do
      # (the page's delivery line, the stale-worker badge), its verdicts
      # (filtered) and whether Verify fresh can run.
      def participant_session_json(reads, features, viewer, current)
        session = reads.session
        turn = reads.audience && { "current_turn" => current }
        status = SessionSummary.shown_status(session, reads.state, turn, owner: session_owner(session.id))
        dir = Session.session_dir(reads.id, state_dir: default_state_dir)
        { id: session.id, title: participant_title(session), status: status,
          bridge_up: !reads.audience.nil?, worker_features: Array(features),
          verdicts: ParticipantView.verdicts(VerifyFresh.verdicts_of(session, dir), viewer),
          verify_unavailable: VerifyAnchor.worker_unavailable?(features) }
      end

      # The show's capabilities (Capabilities, what the page renders): never
      # the editor (it opens this machine's paths), whoever's machine it is.
      def participant_capabilities
        { capabilities: Capabilities.for(@markdown_renderer, editor: false).to_h, editor_url: nil }
      end

      # The show's viewer: Viewer's (kind, id, name, can, client_id) with what
      # #review_viewer says (their mode, cap, usage), whether the session is
      # stopped (only the owner's message starts it again), what it waits
      # for the owner on (+waiting+, the audience's), and, when the worker
      # serves them no live view, the one line that says so.
      def participant_main_viewer(req, reads, queued:, viewer:, waiting:)
        session = reads.session
        review = review_viewer(req, reads.id, session: session, state: reads.state, queued: queued, viewer: viewer)
        Viewer.for(principal(req)).to_h.merge(
          review.slice(:mode, :cap_reached, :usage),
          session_stopped: session.status == Session::STATUS_STOPPED,
          waiting_for_owner: waiting,
          **participant_live_line(reads)
        )
      end

      # The bar's one line when no live view answers (fixed words, never a
      # Bridge detail; it never disables the composer, so a send still wakes
      # an idle-exited worker).
      def participant_live_line(reads)
        line = case reads.live_read
               when "none" then reads.view ? ParticipantMessages::LAST_VISIT : ParticipantMessages::NOT_RUNNING
               when "no_audience" then ParticipantMessages::NO_AUDIENCE
               when "failed" then ParticipantMessages::LIVE_VIEW_FAILED
               end
        line ? { live_unavailable: line } : {}
      end

      # {turn_drawings: {turn_id => {events:, end:}}} as the owner's
      # (SessionShow#turn_drawings_field), each event through
      # ParticipantView.event (a dropped one is left out) and the end
      # through ParticipantView.drawing_end. No cards. Its start's prompt is
      # the filtered messages' (ParticipantView.drawing_start): a turn they
      # show no person's prompt for (an automatic turn, a wake, a delegate
      # child's task; a made drawing's start has no origin to say so)
      # starts with none.
      def participant_drawings_field(lines, messages, viewer)
        stamped = messages.to_set { |item| item["drawn"] }
        shown = lines.select { |line| stamped.include?(line.turn_id) }
        return {} if shown.empty?

        prompts = messages.each_with_object({}) do |message, by_turn|
          next unless message["role"] == "user" && message["turn_id"] && !message["automatic"] && !message["merged"]

          by_turn[message["turn_id"]] = message["content"]
        end
        { turn_drawings: shown.to_h do |line|
          turn = Bridge::TurnAccumulator.from_wire(line.drawing)
          events = participant_events(Bridge::TurnAccumulator.replay_events(turn, cards: false), viewer)
          events = events.map { |event| ParticipantView.drawing_start(event, prompts[line.turn_id.to_s]) }
          [line.turn_id, { events: events, end: ParticipantView.drawing_end(line.end || {}, line.turn_id) }]
        end }
      end

      # The page's join from the audience's fold: the running turn's events
      # since its start (one joined blind starts with its turn_started,
      # made from +current_turn+), then the viewer's own queued turns as
      # turn_enqueued events (TurnAccumulator.join_events' order). Already
      # the participant's events (the audience's gate): no filter here.
      def participant_replay(fold)
        current = fold["current_turn"]
        events = current.is_a?(Hash) ? Array(fold["replay"]).reject { |e| %w[turn_enqueued turn_dequeued].include?(e["type"]) } : []
        events = [{ "type" => "turn_started", **current.except("blind") }, *events] if current.is_a?(Hash) && events.first&.dig("type") != "turn_started"
        events + Array(fold["queued"]).map { |entry| { "type" => "turn_enqueued", **entry } }
      end

      # The join's events (or a finished turn's drawing) through
      # ParticipantView, a private key block withheld across them: each
      # event is redacted on its own, and a block split over two text events
      # (a tool row or a notice between them) would otherwise reach the
      # participant in its second half, which carries no BEGIN line. The
      # guard's state starts at the join's first event (its turn_started)
      # and a turn's end closes any block left open (fail closed within the
      # turn only).
      def participant_events(events, viewer)
        guard = KeyGuard.new
        Array(events).filter_map do |event|
          event = JSON.parse(JSON.generate(event))
          if event["type"] == "generation_chunk"
            guarded = guard.call(event["text"].to_s)
            next nil if guarded.empty?

            event = event.merge("text" => guarded)
          end
          guard.reset! if STREAM_KEY_TURN_END.include?(event["type"].to_s)
          ParticipantView.event(event, viewer)
        end
      end

      # The events a turn's end: a key block left open at one is withheld to
      # it (KeyGuard#reset!), as ParticipantProjector withholds at a turn boundary.
      STREAM_KEY_TURN_END = %w[turn_started turn_completed turn_canceled turn_failed].freeze

      # ?cards=1: a participant gets no cards.
      def participant_cards_read(id)
        return session_not_found(id) unless session_exists?(id)

        json_response(200, { cards: [] })
      end

      # ?tail=1 as the owner's (SessionShow#handle_tail_read): the session's
      # id and status, the turn's answer through ParticipantView (the last
      # one, or ?turn_id='s), the timing filtered. Read from the live
      # snapshot (the messages a participant may read are filtered as the
      # full show's), else the file.
      def participant_tail_read(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        reads = show_reads(id, session)
        viewer = participant_viewer(req, session)
        turn_id = req.GET["turn_id"].to_s.strip
        raw = visible_replies(reads.raw_messages)
        shown = messages_for_display(raw, parts: true, cwd: session.working_directory, markdown: false)
        messages = ParticipantView.messages(shown, viewer)
        answer = participant_answer(messages, turn_id.empty? ? nil : turn_id)
        status = SessionSummary.shown_status(session, reads.state, reads.turn_snapshot, owner: session_owner(session.id))
        json_response(200, {
          tail: true,
          session: { id: id, status: status, used_memory_names: [], prompt_notes: [], prompt_parts: [] },
          messages: with_reply_html([answer].compact),
          # The owner's chi web's own setup notes: never a participant's.
          markdown_warning: nil,
          markdown_tip: nil,
          **participant_capabilities,
          timing: participant_timing(id, live_metrics: reads.state && reads.state["metrics"])
        })
      end

      # The answer of the turn +turn_id+ (the reply after its prompt), else
      # the last reply with text.
      def participant_answer(messages, turn_id)
        if turn_id
          start = messages.index { |message| message["role"] == "user" && message["turn_id"] == turn_id }
          return nil unless start

          turn = messages.drop(start + 1).take_while { |message| message["role"] != "user" || message["merged"] }
          return turn.reverse.find { |message| message["role"] == "assistant" && !message["content"].strip.empty? }
        end
        messages.reverse.find { |message| message["role"] == "assistant" && !message["content"].strip.empty? }
      end

      # ?timing=1: the whole timing, filtered.
      def participant_timing_read(_req, id)
        return session_not_found(id) unless session_exists?(id)

        state = bridge_get_json(id, "state")
        json_response(200, { timing: participant_timing(id, live_metrics: state && state["session_state_snapshot"]&.fetch("metrics", nil)) })
      end

      # The show's timing (SessionShow#timing_payload) as a participant may
      # read it (ParticipantView.timing: durations and speeds only).
      def participant_timing(id, live_metrics:)
        ParticipantView.timing(timing_payload(id, live_metrics: live_metrics))
      end
    end
  end
end
