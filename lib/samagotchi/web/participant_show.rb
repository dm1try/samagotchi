# frozen_string_literal: true

require "json"
require_relative "non_owner_reads"
require_relative "viewer"
require_relative "session_summary"
require_relative "../worker_link"
require_relative "../bridge_client"
require_relative "../session_bundles"
require_relative "../participant_messages"
require_relative "../audience_view_store"
require_relative "../verify_anchor"
require_relative "../verify_fresh"
require_relative "capabilities"

module Samagotchi
  module Web
    # A participant's GET /api/sessions/:id, mixed into App: the main page's
    # session read in the owner's shape (SessionShow#owner_show's keys), made
    # from their audience's snapshot on the worker (the conversation, the
    # turn in progress, the replay, the queue, each finished turn's drawing:
    # filtered there) and, without one, their view on disk
    # (AudienceViewStore). Never the owner's files: the session is
    # loaded without its messages, and no drawing file is read. What a
    # participant never gets is there empty or nil (history, commands, cards,
    # recap, the continue offer, the question, the warnings); the only keys
    # the owner's show lacks are +viewer+'s own, the verdicts' (+fresh_running+,
    # +session.verify_unavailable+) and +panels+ (the bundles' participant_bar
    # panels their role sees, PluginPanelRows; the owner's ride …/context). The light re-reads (?tail=1, ?timing=1,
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

        participant_main_show(req, participant_reads(req, id, participant_session(id)))
      end

      # The session without its conversation (Session.load messages: false):
      # what a participant reads of it is their audience's or their view's.
      def participant_session(id) = @session_class.load(id, state_dir: default_state_dir, messages: false)

      # The reads a participant's main show is made of: their audience's
      # snapshot on the worker's Bridge (+audience+: items, state,
      # event_seq, event_id; nil without one) and the owner's state (the
      # metrics their usage and timing read), never the owner's snapshot.
      # Without the snapshot, their view on disk (+view+:
      # AudienceViewStore, their audience's and grant's, never the query's; nil for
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

      # Their view on disk (AudienceViewStore), by their principal's
      # audience (its name and viewer: their grant's role and id).
      # @return [AudienceViewStore::View, nil]
      def participant_view(req, id)
        ref = principal(req).audience or return nil
        AudienceViewStore.read(Session.session_dir(id, state_dir: default_state_dir), ref.name, ref.viewer)
      end

      # The owner's show's keys, a participant's values (the class comment):
      # the conversation, the running turn, the cursor, what the session
      # waits for and their own queue from their audience (one read, at its
      # cursor, the finished turns' drawings); without one, their view on
      # disk's conversation and drawings. Their usage and timing from the
      # owner's state.
      def participant_main_show(req, reads)
        session = reads.session
        viewer = participant_viewer(req, session)
        fold = reads.audience ? reads.audience["state"] : {}
        current = fold["current_turn"]
        features = WorkerLink.live_features(session.id, state_dir: default_state_dir)
        timing = participant_timing(reads.id, live_metrics: reads.state && reads.state["metrics"])
        drawings = participant_drawings(reads)
        messages = with_reply_html(stamp_drawn_turns(participant_items(reads), drawings.keys))
        queued = reads.audience ? Array(fold["queued"]) : nil
        json_response(200, {
          session: participant_session_json(reads, features, viewer, current),
          history: [],
          messages: messages,
          **participant_drawings_field(drawings, messages),
          failed_turn: nil,
          current_turn: current,
          live_read: reads.live_read,
          replay: participant_replay(fold),
          queued: queued || [],
          queued_commands: [],
          running_command: nil,
          recap: nil,
          saved_recap: nil,
          continue_offer: nil,
          guardrail_warning: nil,
          plugin_warning: nil,
          init_tasks: [],
          cards: [],
          commands: [],
          out_bundles: [],
          # The owner's chi web's own setup notes: never a participant's.
          markdown_warning: nil,
          markdown_tip: nil,
          **participant_capabilities,
          viewer: participant_main_viewer(req, reads, queued: queued, viewer: viewer, waiting: fold["waiting"]),
          pending_question: nil,
          last_event_seq: reads.audience&.fetch("event_seq", nil),
          last_event_id: reads.audience&.fetch("event_id", nil),
          timing: timing,
          fresh_running: VerifyFresh.running(reads.id, state_dir: default_state_dir).map { |row| row[:of] }.uniq,
          panels: plugin_panel_rows(principal(req), slot: "participant_bar", bundles: SessionBundles.of(session))
        })
      end

      # The conversation: the audience's finished turns' items, else their
      # view on disk's (the worker's last write for them), else none. Never
      # the session file's messages.
      def participant_items(reads)
        Array(reads.audience ? reads.audience["items"] : reads.view&.items).grep(Hash)
      end

      # The finished turns' drawings ({turn_id => {events:, end:}}), from the
      # same read as the items; {} without (a worker older than them: plain
      # rows).
      def participant_drawings(reads)
        drawings = reads.audience ? reads.audience["drawings"] : reads.view&.drawings
        drawings.is_a?(Hash) ? drawings : {}
      end

      # The items with each drawn turn's stamp (drawn: its turn id), as
      # MessageDisplay stamps the file's: a turn's opening (a person's
      # prompt, a note that opens it) and its steps, steers and merged
      # lines; a `!cmd`'s record or a note within no turn keeps none.
      def stamp_drawn_turns(items, turn_ids)
        drawn = turn_ids.to_set(&:to_s)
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
        dir = Session.session_dir(reads.id, state_dir: default_state_dir)
        { id: session.id, title: participant_title(session), status: participant_status(reads, current),
          bridge_up: !reads.audience.nil?, worker_features: Array(features),
          verdicts: NonOwnerReads.verdicts(VerifyFresh.verdicts_of(session, dir), viewer),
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

      # The session's status as a participant reads it: idle when a worker
      # says running with no turn in their audience.
      def participant_status(reads, current)
        turn = reads.audience && { "current_turn" => current }
        SessionSummary.shown_status(reads.session, reads.state, turn, owner: session_owner(reads.id))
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
      # (SessionShow#turn_drawings_field), for the stamped turns only: the
      # audience's drawings, already the participant's (ParticipantDrawings
      # in the worker: each event filtered, a key block withheld, the
      # start's prompt the turn's own, no cards).
      def participant_drawings_field(drawings, messages)
        stamped = messages.to_set { |item| item["drawn"] }
        shown = drawings.select { |turn_id, _| stamped.include?(turn_id) }
        shown.empty? ? {} : { turn_drawings: shown }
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

      # ?cards=1: a participant gets no cards.
      def participant_cards_read(id)
        return session_not_found(id) unless session_exists?(id)

        json_response(200, { cards: [] })
      end

      # ?tail=1 as the owner's (SessionShow#handle_tail_read): the session's
      # id and status, the turn's answer (the last one, or ?turn_id='s), the
      # timing filtered. From the show's reads: their audience's items, else
      # their view on disk's; never the session file.
      def participant_tail_read(req, id)
        reads = participant_reads(req, id, participant_session(id))
        turn_id = req.GET["turn_id"].to_s.strip
        answer = participant_answer(participant_items(reads), turn_id.empty? ? nil : turn_id)
        status = participant_status(reads, reads.audience&.dig("state", "current_turn"))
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
          return turn.reverse.find { |message| message["role"] == "assistant" && !message["content"].to_s.strip.empty? }
        end
        messages.reverse.find { |message| message["role"] == "assistant" && !message["content"].to_s.strip.empty? }
      end

      # ?timing=1: the whole timing, filtered.
      def participant_timing_read(_req, id)
        return session_not_found(id) unless session_exists?(id)

        state = bridge_get_json(id, "state")
        json_response(200, { timing: participant_timing(id, live_metrics: state && state["session_state_snapshot"]&.fetch("metrics", nil)) })
      end

      # The show's timing (SessionShow#timing_payload) as a participant may
      # read it (NonOwnerReads.timing: durations and speeds only).
      def participant_timing(id, live_metrics:)
        NonOwnerReads.timing(timing_payload(id, live_metrics: live_metrics))
      end
    end
  end
end
