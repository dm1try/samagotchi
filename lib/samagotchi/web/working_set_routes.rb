# frozen_string_literal: true

require "uri"
require_relative "../working_set"
require_relative "../working_set_part"
require_relative "../llm_context_view"
require_relative "../session_setting"
require_relative "../memory_paths"
require_relative "../worker_link"
require_relative "non_owner_reads"

module Samagotchi
  module Web
    # The working set's routes (web.working_set), mixed into App. See
    # docs/internals/working-set.md (Delivery).
    module WorkingSetRoutes
      # What a working-set build reads off a session: its +messages+ (symbol
      # keys at the top, as paired_runs reads them), the +strategy+ its
      # llm_context summary names, its folder (+cwd+) and its +pins+.
      Source = Data.define(:messages, :strategy, :cwd, :pins)

      # The routes (App::ROUTES takes them whole): the set, an item's
      # timeline, a prompt part as sent. Before /api/sessions/:id.
      ROUTES = [
        ["GET", %r{\A/api/sessions/([^/]+)/working_set\z}, :handle_working_set, :working_set, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/working_set/item\z}, :handle_working_set_item, :working_set_items, :session],
        ["GET", %r{\A/api/sessions/([^/]+)/working_set/part\z}, :handle_working_set_part, :working_set_items, :session]
      ].freeze

      private

      # GET /api/sessions/:id/working_set: the working set as the model has
      # it ({items:, at:, running:}, WorkingSet), what the page overlays on its rows'
      # set when it seeds a session's and when the expanded view opens (a
      # file changed while the session sat idle). A live worker's snapshot
      # messages are the truth, as #handle_show's, else the file's; the
      # strategy is the session's llm_context summary's, the folder its working
      # directory. running: a turn runs. The snapshot's messages lag it, so
      # the answer is then the turn's last :working_set_updated (the
      # snapshot's working_set, TurnAccumulator#working_set); before the
      # turn emitted one, or from an older worker without the field, it is
      # the session's messages, behind that turn's events, and the page
      # keeps theirs (working_set.js newerSnapshot).
      # A participant's is filtered (NonOwnerReads.working_set: the
      # project's files only). The owner's also says which "From the start"
      # parts are stale (parts: [{key, state}], WorkingSetPart.states: the
      # source's text now differs from what was sent; no field: none is),
      # whichever of the
      # three answered, with the parts the part route reads (#prompt_source):
      # so a live idle worker's and an older worker's sessions get them too.
      # A stale part chi changed itself carries by_chi (the same source's
      # messages; while a turn runs only a current one). Never a
      # participant's (no prompt text, D4).
      def handle_working_set(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        live = bridge_get_json(id, "snapshot")
        set = working_set_payload(session, live)
        if principal(req).owner?
          parts, messages = prompt_source(live, session)
          parts = WorkingSetPart.states(parts, root: MemoryPaths.system_dir, cwd: session.working_directory, messages: messages,
                                               running: set[:running] == true)
          return json_response(200, parts.empty? ? set : set.merge(parts: parts))
        end

        viewer = participant_viewer(req, session)
        # Redacted as the stream's event is (the participant audience's gate): a file name may hold a secret's shape.
        shown = Redact.deep(NonOwnerReads.working_set(set, viewer), viewer)
        json_response(200, shown.merge("running" => set[:running] == true))
      end

      # GET /api/sessions/:id/working_set/item?kind=&key=[&now=1][&latest=1]: what the
      # model has of one item, its timeline (WorkingSet.timeline_of: every
      # run of it, in conversation order), the reader's and the popover
      # peek's. Owner only. A live worker with the feature
      # (WorkingSet::ITEM_FEATURE) answers just the item (the Bridge's GET
      # working_set/item: the running turn's view mid-turn, with at and
      # running), passed on as is: no snapshot, no session file; no answer
      # or a failed one is a 502 (the page asks again). Otherwise, or on a
      # 404 (no such route), it is built from messages: an older
      # worker's snapshot messages (they lag a running turn's events), else
      # the file's. Whole texts: the tool limits bound them (read's
      # truncate_at_bytes, the ToolRunner cap). +now+ (a memory): what its
      # latest read would answer now and the diff (WorkingSet.memory_now).
      # +latest+ (the peek): only the events it draws and the counts
      # (WorkingSet::Timeline#peek_h).
      def handle_working_set_item(req, id)
        kind = req.GET["kind"].to_s
        key = req.GET["key"].to_s
        return error_response(400, "invalid_item", WorkingSet::INVALID_ITEM) unless WorkingSet::KINDS.include?(kind) && !key.strip.empty?

        latest = req.GET["latest"] == "1"
        features = WorkerLink.live_features(id, state_dir: default_state_dir)
        if Array(features).include?(WorkingSet::ITEM_FEATURE)
          query = { kind: kind, key: key }
          query[:now] = "1" if req.GET["now"] == "1"
          query[:latest] = "1" if latest
          status, answer = bridge_get(id, "working_set/item?#{URI.encode_www_form(query)}")
          return json_response(200, answer) if status == 200 && answer.is_a?(Hash)
          # No answer, or a failed one: the page marks its ask failed and asks again at the next event, rather than
          # drawing an older worker's lagging messages it would never ask again for. Only a 404 (no such route) falls back.
          unless status == 404
            return error_response(502, "bridge_error", "the session's worker didn't answer the item (#{status || "no reply"})")
          end
        end

        session = @session_class.load(id, state_dir: default_state_dir)
        source = working_set_source(features && bridge_get_json(id, "snapshot"), session)
        timeline = WorkingSet.timeline_of(source.messages, kind: kind, key: key, strategy: source.strategy, cwd: source.cwd)
        body = latest ? timeline.peek_h : timeline.to_h
        if req.GET["now"] == "1" && kind == WorkingSet::MEMORY
          body[:now] = WorkingSet.memory_now(source.messages, key: key, strategy: source.strategy, cwd: source.cwd,
                                             root: MemoryPaths.system_dir)&.to_h
        end
        json_response(200, body)
      end

      # GET /api/sessions/:id/working_set/part?key=[&now=1]: one "From the
      # start" part as chi sent it (WorkingSetPart.answer: the slice of the
      # saved head, or the line that says why not and, under a changed head,
      # the source now). +now+: with the slice, the source now and its diff
      # (a stale row's "now" tab) and when chi gets it (rebuild: restart with
      # a live worker, else next_turn). Owner only: participants see no prompt text. The parts and
      # messages[0] come from one source: a live worker's complete snapshot
      # frame, else the session file. The file is read only when the snapshot
      # is missing or a source lookup needs the session's working directory.
      def handle_working_set_part(req, id)
        key = req.GET["key"].to_s
        return error_response(400, "invalid_part", WorkingSetPart::INVALID) if key.strip.empty?

        live = bridge_get_json(id, "snapshot")
        source = prompt_snapshot(live)
        if source
          parts, messages = source
          cwd = live["working_directory"]
          if cwd.nil? && prompt_part_needs_cwd?(parts, messages, key, req.GET["now"] == "1")
            session = @session_class.load(id, state_dir: default_state_dir)
            cwd = session.working_directory
          end
        else
          session = @session_class.load(id, state_dir: default_state_dir)
          parts = session.prompt_parts
          messages = session.messages
          cwd = session.working_directory
        end
        body = WorkingSetPart.answer(parts: parts, messages: messages, key: key,
                                     older_worker: !live.nil? && WorkingSetPart.older_worker?(live.dig("snapshot", "chi_version")),
                                     running: !live&.dig("snapshot", "current_turn").nil?, root: MemoryPaths.system_dir,
                                     cwd: cwd, now: req.GET["now"] == "1", live: !live.nil?)
        return error_response(404, "unknown_part", WorkingSetPart::UNKNOWN) unless body

        json_response(200, body)
      end

      # A complete live snapshot source for the part route; otherwise nil.
      def prompt_snapshot(live)
        state = live.is_a?(Hash) ? live["session_state_snapshot"] : nil
        snapshot = live.is_a?(Hash) ? live["snapshot"] : nil
        return unless state.is_a?(Hash) && state["prompt_parts"].is_a?(Array) &&
                      snapshot.is_a?(Hash) && snapshot["messages"].is_a?(Array)

        [state["prompt_parts"], snapshot["messages"]]
      end

      def prompt_part_needs_cwd?(parts, messages, key, now)
        parts = PromptPart.list(parts)
        index = PromptPart.keys(parts).index(key)
        part = parts[index]
        return false unless part && part.at && WorkingSet::Locator::FETCHED.include?(part.kind)

        head = Array(messages).first
        text = head.is_a?(Hash) && ContextNote.system_head?(head) ? (head[:content] || head["content"]) : nil
        text.is_a?(String) && (now || PromptPart.digest_of(text, 16) != part.head)
      end

      # Prompt data for the working-set list route, which already loads the session.
      def prompt_source(live, session)
        state = live.is_a?(Hash) ? live["session_state_snapshot"] : nil
        return [state["prompt_parts"], Array(live.dig("snapshot", "messages"))] if state.is_a?(Hash) && state["prompt_parts"].is_a?(Array)

        [session.prompt_parts, session.messages]
      end

      def working_set_payload(session, live)
        worker_snapshot = live && live["snapshot"]
        running = !worker_snapshot&.dig("current_turn").nil?
        turn_set = running && running_working_set(live["snapshot"]["working_set"])
        return turn_set.merge(running: true) if turn_set

        idle_set = idle_working_set(worker_snapshot && worker_snapshot["idle_working_set"]) unless running
        return idle_set.merge(running: false) if idle_set

        source = working_set_source(live, session)
        snapshot = WorkingSet.build(source.messages, cwd: source.cwd, strategy: source.strategy, pins: source.pins)
        snapshot.to_h.merge(running: running)
      end

      # What a build from messages reads (+live+: the worker's Bridge
      # snapshot answer, nil without a worker): the worker's snapshot
      # messages, as #handle_show reads them, else the file's; the strategy
      # the worker's llm_context summary names, else the saved chip's.
      # @return [Source]
      def working_set_source(live, session)
        messages = live_or_saved(live && live["snapshot"], "messages") { session.messages }
        # A snapshot's entries have string keys (paired_runs reads symbols).
        messages = WorkingSetPart.symbolized(messages)
        llm_context = SessionSetting::LLM_CONTEXT.snapshot_value(live && live["session_state_snapshot"]) do
          SessionSetting::LLM_CONTEXT.saved_summary(session, registry: host_registry)
        end
        Source.new(messages: messages, strategy: working_set_strategy(llm_context), cwd: session.working_directory,
                   pins: session.working_set_pins)
      end

      # The running turn's set from a worker's snapshot ({"items", "at"}), as
      # {items:, at:}; nil when it has none (none emitted yet, an older worker).
      def running_working_set(set)
        return nil unless set.is_a?(Hash) && set["items"].is_a?(Array) && set["at"].is_a?(Integer)

        { items: set["items"], at: set["at"] }
      end

      # The worker's between-turns working set ({"items", "at", optional
      # "adds"}); nil for an older or malformed snapshot.
      def idle_working_set(set)
        return nil unless set.is_a?(Hash) && set["items"].is_a?(Array) && set["at"].is_a?(Integer)
        return nil if set.key?("adds") && !set["adds"].is_a?(Array)

        { items: set["items"], at: set["at"] }.tap do |snapshot|
          snapshot[:adds] = set["adds"] if set.key?("adds")
        end
      end

      # The strategy an llm_context summary names ("none", "stale,forget"), as
      # LLMContextView takes it; none when there is no chip.
      def working_set_strategy(llm_context)
        named = llm_context.is_a?(Hash) ? (llm_context[:strategy] || llm_context["strategy"]).to_s : ""
        layers = named.split(",").map(&:strip).reject { |layer| layer.empty? || layer == "none" }
        layers.empty? ? LLMContextView::NONE : layers.map(&:to_sym)
      end
    end
  end
end
