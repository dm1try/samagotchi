# frozen_string_literal: true

require_relative "../session"
require_relative "../answer_refs"
require_relative "../answer_tail"
require_relative "../block_fix/stamp"
require_relative "../peer_note"
require_relative "../context_note"
require_relative "../image_store"
require_relative "../message_parts"
require_relative "../llm_context_forms"
require_relative "../llm_context_refs"
require_relative "../log"
require_relative "../working_set_part"
require_relative "../message_time"
require_relative "../objectives"
require_relative "../output_formatter"
require_relative "../recap_place"
require_relative "../recap_store"
require_relative "../ref"
require_relative "../revise_anchor"
require_relative "../steer"
require_relative "../turn_note"
require_relative "../bridge/card_store"
require_relative "../bridge/turn_drawings"

module Samagotchi
  module Web
    # How chi web shows saved messages and cards: a session's history as
    # display items (messages_for_display, which ParticipantReview reads
    # too), an answer as its parts and refs, a card's body as HTML, and POST
    # /api/render, the markdown read of a text the page already shows.
    # Included in App: its ROUTES name handle_render, and its helpers
    # (json_response, error_response, parse_json, request_body,
    # default_state_dir) and ivars (@manager, @session_class, @state_dir,
    # @markdown_renderer) answer. See docs/architecture.md (chi web's routes).
    module MessageDisplay
      # A POST /api/render body may be this big: a decision message is a few
      # KB, and the cap bounds the work a page can ask for.
      MAX_RENDER_BYTES = 64 * 1024
      # A delegate report's leading "session: <id>" / "status: <s>" lines
      # (Tools::DelegateWait.result).
      REPORT_HEADER = /\A((?:(?:session|status): [^\n]*\n)+)/

      private

      # A delegate report's text as the markdown it renders from: its header
      # lines one to a line and a paragraph of their own, so a "---" after
      # them is a rule, not a heading's underline.
      def report_markdown(text)
        text.sub(REPORT_HEADER) { "#{Regexp.last_match(1).lines.map(&:chomp).join("  \n")}\n\n" }
      end

      # The recap saved with the session and how many user turns came since:
      # a live worker's (it counts against its Engine's messages), else
      # recap.json against the session file. A stopped session gets its
      # recap without a worker being woken.
      # The last turn it covers names its place (opening_id, RecapPlace);
      # an older worker's saved_recap has none: the page counts turns_since.
      # @return [Hash, nil] {text:, turns_since:, opening_id:, created_at:}
      #   (created_at: when it was written, UTC ISO; absent from an older
      #   recap)
      def saved_recap_for(id, session, turn_snapshot)
        if turn_snapshot
          saved = turn_snapshot["saved_recap"]
          return saved && { text: saved["text"], turns_since: saved["turns_since"].to_i, opening_id: saved["opening_id"],
                            created_at: saved["created_at"] }.compact
        end

        saved = RecapStore.read(@session_class.session_dir(id, state_dir: default_state_dir))
        return nil unless saved

        messages = Array(session.messages)
        covered = saved[:covered].to_i
        since = messages.drop(covered).count { |m| Samagotchi::Speaker.turn_opening?(m) }
        { text: saved[:text], turns_since: since, opening_id: RecapPlace.opening_id(messages, covered),
          created_at: saved[:created_at] }.compact
      rescue StandardError
        nil
      end

      # The step (iteration) that answered the steer or merged input at
      # +index+: one past the model messages between it and the turn's
      # prompt.
      def steer_step(list, index)
        list[0...index].reverse_each.take_while { |m| !Samagotchi::Speaker.turn_prompt?(m) }
                       .count { |m| %w[model assistant].include?((m[:role] || m["role"]).to_s) } + 1
      end

      def read_history(id)
        raw = @manager.read_responses(id, since_time: nil, state_dir: @state_dir)
        raw.map { |chunk| OutputFormatter.strip(chunk) }.reject(&:empty?)
      rescue StandardError
        []
      end

      # @param msgs [Array<Hash>] a session's messages; symbol keys from disk,
      #   string keys from a Bridge snapshot
      # @param parts [Boolean] the participant review's: each assistant
      #   message also carries what it did (MessageParts: thinking, tool
      #   calls with params and output), and a message with nothing to show
      #   but that (a text-less step) is kept with empty content
      # @param cwd [String, nil] the session's working directory (the parts'
      #   tool titles are relative to it)
      # @param markdown [Boolean] false: no html for a delegate report, an
      #   answer or a peer's text (the participant review drops them and renders its replies
      #   from their redacted text, ParticipantReview#with_reply_html)
      # @param drawings [Array<Bridge::TurnDrawings::Line>, nil] the owner
      #   show's lines (TurnDrawings.cover against +msgs+): each item of a
      #   kind a drawing draws (#drawn_kind?) from a line's range gets
      #   `drawn: <turn_id>`, a step its outputs' ✂ marks as `marks:
      #   {tool_id => edit}` (an overlay on the drawing's rows), and a
      #   text-less step stays (empty content: its marks, the turn's last
      #   step); nil: no stamps (the participant review, a lone answer)
      # @param forms [LLMContextForms::Result, nil] the owner show's: each
      #   item of an entry gets its +ref+ (LLMContextRefs: a step's its step
      #   ref), always (messages-edit P4c: the page's pill names any entry), and
      #   an edited one what the model reads in its place (+llm+; a step's rows
      #   by output id, in its marks' +llm+: #with_forms), only in a session
      #   that holds an edit; nil: neither (the participant review, a lone answer)
      def messages_for_display(msgs, parts: false, cwd: nil, markdown: true, drawings: nil, forms: nil)
        filtered = []
        list = Array(msgs)
        steps = !drawings.nil?
        # Each item's message index, for the drawings' stamps.
        origins = []
        # The outputs' ✂ marks (LLM context edits), by id, for the parts
        # and the drawn steps.
        marks = parts || steps ? MessageParts.edit_marks(list) : {}
        # The list before each objectives note, for what its entry says changed.
        objectives = nil
        list.each_with_index do |m, index|
          origins.fill(index - 1, origins.size...filtered.size)
          role = (m[:role] || m["role"]).to_s
          content = (m[:content] || m["content"]).to_s
          if Samagotchi::ContextNote.note?(m)
            note = { role: "note", content: Samagotchi::ContextNote.text_of(m), label: Samagotchi::ContextNote.label_of(m), **time_of(m) }
            # The chip it is about and, for a peer's answer, whose (as the
            # live :context_added carries them).
            context_source = Samagotchi::ContextNote.fetch(m, :context_source)
            note[:context_source] = context_source.to_s if context_source
            peer = Samagotchi::ContextNote.fetch(m, :peer)
            note[:peer] = peer if peer.is_a?(Hash)
            peer_html = markdown && peer_text_html(peer, note[:content])
            note[:peer_html] = peer_html if peer_html
            payload = Samagotchi::ContextNote.fetch(m, :objectives)
            entry = payload && Samagotchi::Objectives.entry(payload, before: objectives)
            if entry
              note[:objectives] = entry
              objectives = Samagotchi::Objectives.from_payload(payload)
            end
            # A context wake turn's note starts that turn (Speaker.turn_prompt?):
            # the page opens the turn with it and pairs it with its record.
            if Samagotchi::Speaker.turn_prompt?(m)
              note[:turn_start] = true
              note[:turn_id] = (m[:turn_id] || m["turn_id"]).to_s
              note.merge!(revises_of(m))
            end
            filtered << note
            next
          end
          # A plugin's steer: a row of the step that answered it, which the
          # page finds by `step`.
          if Samagotchi::Speaker.steer?(m)
            filtered << { role: "steer", content: content, source: (m[:source] || m["source"]).to_s, step: steer_step(list, index), **time_of(m) }
            next
          end
          # A turn that ended with no answer (TurnNote.empty's marker): its
          # empty steps (with ?parts=1) and the item the page draws its
          # notice from; the note itself stays hidden.
          if (marker = Samagotchi::TurnNote.empty_answer(m))
            filtered.concat(empty_answer_items(marker, parts: parts, steps: steps, cwd: cwd))
            next
          end
          next if role == "system"
          next if role == "tool_response"
          # KernelLoop's recovery line: a row of its turn the page showed as
          # nothing live (no turn opens with it, Speaker.recovery?).
          next if Samagotchi::Speaker.recovery?(m)

          stripped = Samagotchi::OutputFormatter.strip_markup(content)
          step = %w[model assistant].include?(role)
          did = parts && step ? message_parts(list, index, cwd, marks) : nil
          next if stripped.empty? && did.nil? && !(steps && step && MessageParts.something?(m))

          norm_role = role == "model" ? "assistant" : role
          # normalize assistant vs model, keep user as is
          norm_role = "assistant" if %w[assistant model].include?(norm_role)
          norm_role = "user" if norm_role == "user"
          next unless %w[user assistant].include?(norm_role)

          message = { role: norm_role, content: stripped, **time_of(m) }
          client_id = m[:client_id] || m["client_id"]
          message[:client_id] = client_id.to_s if norm_role == "user" && client_id
          # Merged into the running turn (Speaker::INPUT_KIND): part of it,
          # read by step +step+; a wake turn's report starts its turn
          # (Speaker.turn_prompt?). Its sender (a delegate report, chi send):
          # the page's label.
          if norm_role == "user" && Samagotchi::Speaker.input?(m)
            message.merge!(merged: true, step: steer_step(list, index)) unless Samagotchi::Speaker.turn_prompt?(m)
            source = (m[:source] || m["source"]).to_s
            message[:source] = source unless source.empty?
            # A delegate report is the child's markdown: rendered as an
            # answer is (its copy source stays the text). Another user line
            # stays plain.
            if markdown && source == Samagotchi::Speaker::DELEGATE_REPORT && @markdown_renderer.available?
              message[:html] = @markdown_renderer.render(report_markdown(stripped))
            end
          end
          # The turn it started (Engine): the page pairs it with that turn's
          # record by this, not by its place.
          turn_id = m[:turn_id] || m["turn_id"]
          message[:turn_id] = turn_id.to_s if norm_role == "user" && turn_id
          # An opening no turn ran (TurnFlow#abort_continue!'s reason): its own
          # id, which a card's stamp names (Bridge::CardPlaces#opening_of).
          opening_id = m[:opening_id] || m["opening_id"]
          message[:opening_id] = opening_id.to_s if norm_role == "user" && opening_id && !turn_id && !message[:merged]
          # The turn it revised (a Revise stack, TurnStages::VerifyAnchors#stamp_opening), and
          # whether it was a Verify turn (the page offers no Revise on its
          # answer).
          if norm_role == "user" && turn_id && !message[:merged]
            # The owner didn't type it (Speaker.closed_sender?, by its
            # client id: an agent, a schedule, a child brief, a plugin, chi
            # send): the page draws it closed, as a delegate report.
            message[:agent] = true if Samagotchi::Speaker.agent_opening?(m)
            message.merge!(revises_of(m))
            message[:verify] = true if Samagotchi::VerifyAnchor.from(m[:verify] || m["verify"])
          end
          # A participant's message names them (the page's author badge).
          if norm_role == "user"
            message.merge!(Samagotchi::Steer.author_fields(m[:author] || m["author"], m[:author_name] || m["author_name"]))
            # Its turn's mode (review or pair: the badge, Apply under a review turn only).
            mode = m[:participant_mode] || m["participant_mode"]
            message[:participant_mode] = mode.to_s if mode && message[:author]
          end
          images = m[:images] || m["images"]
          message[:images] = Array(images).map { |ref| ImageStore.symbolize(ref).slice(:file, :name, :width, :height) } if norm_role == "user" && images.is_a?(Array) && !images.empty?
          if norm_role == "assistant"
            # What an after_turn hook presented (AnswerDisplay): rendered and
            # copied in place of the answer, sanitised the same way; content
            # stays the model's text, which the page finds the bubble by.
            display = m[:display] || m["display"]
            shown = display.is_a?(String) ? Samagotchi::OutputFormatter.strip_markup(display) : ""
            message[:display] = shown unless shown.strip.empty?
            rendered = message[:display] || stripped
            fixes = Samagotchi::BlockFix.stamps(m)
            message[:html] = @markdown_renderer.render(rendered, block_fixes: fixes) if markdown && !rendered.empty? && @markdown_renderer.available?
            # A block was fixed in it: a reload's drawn turn takes this answer
            # even though what streamed differs (turn_block.js savedAnswer).
            message[:block_fixed] = true if fixes.any? { |entry| entry[:state] == "fixed" }
            # The refs after_turn hooks attached (AnswerRefs), checked again:
            # a stored file is never trusted. Never raises.
            refs = Samagotchi::AnswerRefs.for_display(m[:display_refs] || m["display_refs"], cwd: cwd)
            message[:display_refs] = refs unless refs.empty?
          end
          message[:parts] = did if did
          step_marks = steps && step ? output_marks(list, index, cwd, marks) : {}
          message[:marks] = step_marks unless step_marks.empty?
          filtered << message
        end
        origins.fill(list.size - 1, origins.size...filtered.size)
        filtered = with_forms(filtered, origins, list, forms) if forms
        stamp_drawn(filtered, origins, Array(drawings))
      rescue StandardError
        []
      end

      # The roles of the entries an item of each display role can be.
      FORM_ROLES = { "user" => %w[user], "assistant" => %w[model assistant], "note" => nil, "steer" => %w[user] }.freeze

      # +items+ with each one's ref, an entry's "#57:3fa2", a step's
      # "step:t41" (messages-edit P4c: on every item, so the page's pill names
      # any entry), and its Model's view form (+forms+, LLMContextForms:
      # messages-edit P4b), only in a session that holds an edit (its rows'
      # forms, by output id, merged into its marks as +llm+). A ref is made on the whole conversation (symbol keys at the
      # top, as LLMContextRefs reads them), so it resolves on it. Anything
      # that fails leaves the items as they were: no edit data, never a
      # blank history.
      def with_forms(items, origins, list, forms)
        entries = WorkingSetPart.symbolized(list)
        items.each_with_index.map do |item, i|
          index = origins[i]
          entry = entries[index]
          roles = FORM_ROLES.fetch(item[:role], [])
          next item unless entry.is_a?(Hash) && (roles.nil? || roles.include?(entry[:role].to_s))

          step = LLMContextView.step?(entry)
          ref = step ? LLMContextRefs.step_ref(entries, index) : LLMContextRefs.entry_ref(entries, index)
          out = ref ? item.merge(ref: ref) : item
          next with_output_forms(out, entries, index, forms) if step

          forms.entries[index] ? out.merge(llm: forms.entries[index]) : out
        end
      rescue StandardError => e
        Log.debug(:web, "with_forms_failed", error: e.class.name)
        items
      end

      # A step's item with its rows' forms (by output id) in its marks.
      def with_output_forms(item, entries, index, forms)
        return item if forms.outputs.empty?

        ids = LLMContextView.step_results(entries, index).flat_map { |at| ToolIds.refs_at(entries, at).map(&:id) }
        found = ids.select { |id| forms.outputs.key?(id) }
        return item if found.empty?

        marks = (item[:marks] || {}).dup
        found.each { |id| marks[id] = (marks[id] || {}).merge(llm: forms.outputs[id]) }
        item.merge(marks: marks)
      end

      # A peer's text in its note (+peer+'s `inline`), rendered as an
      # answer is: the bubble draws it at once (peer_note.js), so a history
      # read asks for no render per bubble. nil without a block or a renderer.
      def peer_text_html(peer, content)
        return nil unless peer.is_a?(Hash) && (peer["inline"] || peer[:inline]) && @markdown_renderer.available?

        text = Samagotchi::PeerNote.text_of(content)
        text && @markdown_renderer.render(text)
      end

      # The ✂ marks of the outputs right after the model message at +index+,
      # by output id, as its parts have them (a stub's size from its own
      # output): its parts are read only when +marks+ (the session's, by
      # output id) names one of them.
      def output_marks(list, index, cwd, marks)
        return {} if marks.empty?

        responses = list.drop(index + 1).take_while { |r| (r[:role] || r["role"]).to_s == "tool_response" }
        return {} unless responses.any? { |r| Array(r[:tool_ids] || r["tool_ids"]).any? { |id| marks.key?(id.to_s) } }

        tools = Array(message_parts(list, index, cwd, marks)&.dig(:tools))
        tools.filter_map { |tool| [tool[:tool_id], tool[:edit]] if tool[:tool_id] && tool[:edit] }.to_h
      end

      # +items+ with a drawn turn's stamp on each item of a kind its drawing
      # draws (the opening, steps, steers, merged lines, the empty answer):
      # a context note, a `!cmd`'s record and anything else keep today's
      # place. +origins+: each item's message index.
      # One walk: +drawings+ are sorted apart by range, +origins+ never go
      # back.
      def stamp_drawn(items, origins, drawings)
        return items if drawings.empty?

        at = 0
        items.each_with_index.map do |item, i|
          at += 1 while at < drawings.size && drawings[at].to <= origins[i]
          line = drawings[at] if at < drawings.size && drawings[at].range.cover?(origins[i])
          line && drawn_kind?(item) ? item.merge(drawn: line.turn_id) : item
        end
      end

      def drawn_kind?(item)
        case item[:role]
        when "note" then item[:turn_start] == true
        when "user" then !(item[:turn_id].nil? && item[:content].match?(/\A!\(.*\)\n/))
        else %w[assistant steer empty_answer].include?(item[:role])
        end
      end

      # A turn opening's Revise stamp as {revises: {turn_id:}}, checked again
      # (a stored file is never trusted), or nothing.
      def revises_of(message)
        anchor = Samagotchi::ReviseAnchor.from(message[:revises] || message["revises"])
        anchor ? { revises: anchor.to_h } : {}
      end

      # The entry's wall time (MessageTime: the page's hover and gap
      # dividers) as {at:}, or nothing for an entry saved without one.
      def time_of(message)
        at = Samagotchi::MessageTime.of(message)
        at.is_a?(String) && !at.empty? ? { at: at } : {}
      end

      # A no-answer turn's marker as display items: each empty step that
      # has something to show (its thinking) as a text-less assistant step
      # (only with +parts+ or +steps+, as other text-less steps; its parts
      # with +parts+), then { role: "empty_answer", retries: }.
      def empty_answer_items(marker, parts:, steps:, cwd:)
        saved = parts || steps ? Array(marker[:steps] || marker["steps"]) : []
        items = saved.filter_map do |step|
          did = step.is_a?(Hash) ? MessageParts.for_message(step, [], cwd: cwd) : nil
          { role: "assistant", content: "", **(parts ? { parts: did } : {}) } if did
        end
        refusal = marker[:refusal] || marker["refusal"]
        items << { role: "empty_answer", content: "", retries: (marker[:retries] || marker["retries"]).to_i, refusal: refusal }.compact
      end

      # The last turn failed and its prompt went back to the user: the
      # prompt (session.last_prompt) and why, for the page to show after the
      # conversation as it did live. nil otherwise.
      def failed_turn_for(session, msgs)
        summary = Samagotchi::TurnNote.restored_failure(msgs)
        prompt = session.last_prompt.to_s
        return nil if summary.nil? || prompt.strip.empty?

        { prompt: prompt, summary: summary }
      end

      # The parts of the assistant message at +index+, with the tool_response
      # messages right after it; +marks+: the session's ✂ marks
      # (MessageParts.edit_marks).
      def message_parts(list, index, cwd = nil, marks = {})
        responses = list.drop(index + 1).take_while { |r| (r[:role] || r["role"]).to_s == "tool_response" }
        MessageParts.for_message(list[index], responses, cwd: cwd, marks: marks)
      end

      # The last message messages_for_display shows as an answer
      # (AnswerTail), as a list of at most one: only that one is rendered.
      # +cwd+: the session's folder, for its file refs (nil from a live
      # worker's tail: its refs were held to the folder when they were added).
      def last_assistant_for_display(msgs, turn_id: nil, cwd: nil)
        messages_for_display([AnswerTail.find(msgs, turn_id: turn_id)].compact, cwd: cwd)
      end

      # +answer+ without its file refs (the rest kept), for a read that
      # knows no folder to check them against.
      def without_file_refs(answer)
        return answer unless answer.is_a?(Hash)

        key = [AnswerRefs::KEY.to_s, AnswerRefs::KEY].find { |name| answer[name].is_a?(Array) } or return answer
        answer.merge(key => answer[key].reject { |ref| ref.is_a?(Hash) && (ref["kind"] || ref[:kind]).to_s == Ref::FILE })
      end

      # The worker's last cards and between-turns notices (Bridge
      # cards: CardStore#list), else (no live worker) the ones the last
      # worker saved in the session's folder (#saved_cards), a card's body as
      # body_html: rendered markdown when the renderer is on, else the
      # escaped text in a <pre>, and a question card's refs checked again
      # (#with_question_refs; +cwd+ the session's folder, nil where the
      # session file isn't read: a file ref then stays only absolute).
      # @return [Array<Hash>]
      def cards_for_display(cards, cwd: nil)
        Array(cards).filter_map do |card|
          next unless card.is_a?(Hash)
          if card["type"].to_s == "question" && card["pending_question"].is_a?(Hash)
            next card.merge("pending_question" => with_question_refs(card["pending_question"], cwd: cwd))
          end
          next card unless card["type"].to_s == "card"

          card.merge("body_html" => card_body_html(card["body"].to_s))
        end
      end

      # As JSON has them (string keys and values), like a snapshot's.
      def saved_cards(id, messages: nil)
        JSON.parse(JSON.generate(Samagotchi::Bridge::CardStore.saved(Session.session_dir(id, state_dir: default_state_dir), messages: messages)))
      rescue StandardError
        []
      end

      def card_body_html(body)
        return "" if body.strip.empty?

        html = @markdown_renderer.render(body) if @markdown_renderer.available?
        html || "<pre>#{CGI.escapeHTML(body)}</pre>"
      end

      # POST /api/render {text}: the page's markdown read for a text it
      # already shows (the stage's asking text, a resolved question card's
      # reply), session-free. {html: nil} when markdown is off or
      # commonmarker is missing: the page keeps the raw text.
      def handle_render(req)
        body = parse_json(request_body(req, MAX_RENDER_BYTES, what: "a text to render"))
        return error_response(400, "invalid_json", "give {text}") unless body.is_a?(Hash) && body["text"].is_a?(String)

        html = @markdown_renderer.render(body["text"]) if @markdown_renderer.available?
        json_response(200, { html: html })
      end
    end
  end
end
