# frozen_string_literal: true

require "time"
require_relative "../client_id"
require_relative "../served_model"
require_relative "../image_store"
require_relative "../llm_context_overflow"
require_relative "../turn_note"
require_relative "../steer"
require_relative "../participant_name"
require_relative "../steer_cut"
require_relative "../steer_cut_note"
require_relative "../memory_index/size"
require_relative "../prompt_note"
require_relative "../prompt_files"
require_relative "../session_config"
require_relative "../message_time"
require_relative "../tools/task_record"
require_relative "model_segments_text"
require_relative "../ref"
require_relative "../plugin/card"
require_relative "reply_block"

module Samagotchi
  class TerminalUI
    # Line formatting shared by the attached view and a one-shot: colour, the
    # `tool>` line, elapsed durations. Pure apart from reading whether
    # $stdout is a colour terminal.
    module Formatting
      include ModelSegmentsText
      include ReplyBlock

      # The /stats text for a metrics snapshot, for the attached view (an
      # instance includes the module) and for `chi sessions stats`
      # (no UI: the same text from the CLI).
      # @return [String] "(no metrics yet)" without a snapshot
      def self.format_session_metrics(snapshot)
        (@formatter ||= Object.new.extend(Formatting)).format_session_metrics(snapshot)
      end

      def format_tool_activity_line(activity, duration_ms: nil)
        status = activity[:status].to_s
        elapsed_suffix = duration_ms.nil? ? "" : " (#{format_elapsed_duration(duration_ms)})"
        "#{paint("tool>", 36)} #{activity[:action]} (#{activity[:tool]}#{tool_params_suffix(activity)}): " \
          "#{paint(status, status_color(status))}#{elapsed_suffix}"
      end

      # What a tool line says the call did: the model's description of a
      # command (": List the specs") in place of its cut params, else the
      # params, dim; then, dim, the name the model called it by when that was
      # an alias's (" (called as bash)"), or the tool it was reached through
      # (" (via call_tool)").
      def tool_params_suffix(activity)
        description = activity[:description].to_s.strip
        params = activity[:params].to_s.strip
        suffix = if !description.empty? then ": #{description}"
                 elsif !params.empty? then " #{paint(params, 90)}"
                 else ""
                 end
        called_as = activity[:called_as].to_s
        suffix = "#{suffix}#{paint(" (called as #{called_as})", 90)}" unless called_as.empty?
        via = activity[:via].to_s
        via.empty? ? suffix : "#{suffix}#{paint(" (via #{via})", 90)}"
      end

      # Green ok, yellow stopped (a wait the user's Stop ended), red the rest.
      def status_color(status)
        { "ok" => 32, "stopped" => 33 }.fetch(status, 31)
      end

      # "[image shot.png 1280×800 · ~1.3k tokens]", dim: a turn's image.
      def format_image_line(ref)
        paint("[image #{ImageRef.label(ImageStore.symbolize(ref))}]", 90)
      end

      STEER_PREVIEW = 80

      # Who a steer names as its sender: a plugin's own label, chi's sender
      # ids in words (the web's format.js steerSender agrees;
      # spec/shared/labels_matrix.json). "": no one named.
      STEER_SENDERS = { "parent_agent" => "parent agent", "chi_send" => "chi send", "plugin_send" => "plugin",
                        "delegate_report" => "delegate report" }.freeze

      def steer_sender(source)
        STEER_SENDERS.fetch(source.to_s, source.to_s)
      end

      # "check-in> nudged: <text>", dim, one line cut: a plugin's steer
      # (Steer) in the running turn or the join's last exchange.
      def format_steer_line(source:, text:)
        first = text.to_s.strip.split("\n").first.to_s
        first = "#{first[0, STEER_PREVIEW - 1]}…" if first.length > STEER_PREVIEW || text.to_s.strip.include?("\n")
        sender = steer_sender(source)
        paint("#{sender.empty? ? "plugin" : sender}> nudged: #{first}", 90)
      end

      # "↻ empty answer, asking again (1/1)": the loop retries an empty answer;
      # "↻ cut by loop-guard, asking again (1/1)" after a plugin cut it;
      # "↻ malformed answer, …" after a corrupt native generation.
      def format_empty_retry_line(event)
        what = if event[:stopped_by] then "cut by #{event[:stopped_by]}"
               elsif event[:malformed] then "malformed answer"
               else "empty answer"
               end
        paint("↻ #{what}, asking again (#{event[:attempt]}/#{event[:of]})", 90)
      end

      # "↪ cut in for your message": a message for the running turn cut a
      # generation that was only thinking (Engine#cut_for_steer); an empty
      # or unknown source is the user's.
      STEER_CUT_FOR = { "chi_send" => "a message sent with chi send", "parent_agent" => "the parent agent's message" }.freeze

      def format_steer_cut_line(event)
        source = event[:source].to_s
        whose = if ClientId.agent?(source) then "a message from the agent #{ClientId.agent_name(source)}"
                else STEER_CUT_FOR.fetch(source, "your message")
                end
        paint("↪ cut in for #{whose}", 90)
      end

      # What a line submitted at the open prompt says became of it: a plain
      # line goes in at the running turn's next step boundary (nothing cuts
      # unless the message asked for it), /cut's answer (SteerCutNote), and
      # /queue's waiting for the end.
      NEXT_STEP_NOTE = "(goes in at the next step)"
      # A bare /cut or /queue (ComposerRoute's :usage).
      STEER_CHOICE_USAGE = "(/cut and /queue need a message: /cut TEXT, /queue TEXT)"
      # A /cut TEXT or /queue TEXT with no turn running: the text is sent
      # at once, a normal turn (ComposerRoute routes it on as a line).
      STEER_CHOICE_IDLE = "(nothing is running: sent now)"

      # The /cut answer's words (SteerCutNote.for), for a UI that includes the module.
      def steer_cut_note(outcome, after = nil) = SteerCutNote.for(outcome, after)

      # "✂ forgot 2 outputs, stubbed 1 stale read · frees ~4.1k tokens (paid
      # off)": a batch of LLM context edits went in (LLMContextNotice builds
      # the line; the web prints the same), dim like the retry row.
      def format_llm_context_line(event)
        paint(event[:text].to_s.empty? ? "✂ LLM context edited" : event[:text].to_s, 90)
      end

      # "no answer: the model returned nothing (after 1 retry)", dim like the
      # retry row: a turn that ended with no answer, or "no answer: refused
      # by the provider (cyber)" for a +refusal+ (TurnNote.empty_answer_line).
      def format_empty_answer_line(retries, refusal = nil)
        paint(TurnNote.empty_answer_line(retries, refusal: refusal), 90)
      end

      # "↻ retrying (503) in 4.0s, 2/5": the live status while the provider
      # is asked again (generation_retrying), worded as the web words it
      # (turn_events.js retryStatusLine; spec/shared/labels_matrix.json):
      # why (the HTTP status, the error's short class name, "stream
      # dropped" for a dropped stream's step asked again, or that the
      # conversation was too long and is trimmed now), the wait before
      # it, and the retry of all the retries there will be.
      def format_generation_retry_line(event)
        why = if event[:reason] == LLMContextOverflow::REASON then "conversation too long, trimmed"
              elsif event[:restarted] then "stream dropped"
              else retry_cause(event)
              end
        delay = Float(event[:next_delay], exception: false)
        text = +"\u21bb retrying"
        text << " (#{why})" unless why.empty?
        text << " in #{format("%.1f", (delay * 10).round / 10.0)}s" if delay&.finite?
        text << ", #{event[:attempt]}#{"/#{event[:max_retries]}" if event[:max_retries]}" if event[:attempt]
        text
      end

      # What failed, for a retry line: the HTTP status, else the error's
      # class name without its namespace (Errno::ECONNREFUSED: ECONNREFUSED).
      def retry_cause(event)
        status = event[:status]
        return status.to_s unless status.nil? || status.to_s.empty? || status.to_s == "0"

        event[:error_class].to_s.split("::").last.to_s
      end

      # " → image 1280×800" after a tool line whose tool read an image.
      def format_tool_image_suffix(images)
        refs = Array(images).map { |ref| ImageStore.symbolize(ref) }
        return "" if refs.empty?

        " #{paint(refs.map { |ref| "→ image #{ref[:width]}×#{ref[:height]}" }.join(", "), 90)}"
      end

      # An edit/write row's change, after the row: " +3 −1" (green, red).
      # +diff+ is EditPreview's hash, symbol or string keys (SSE, snapshot).
      def format_tool_diff_suffix(diff)
        return "" unless diff.is_a?(Hash)

        get = ->(key) { diff[key] || diff[key.to_s] }
        " #{paint("+#{get.call(:added).to_i}", 32)} #{paint("\u2212#{get.call(:removed).to_i}", 31)}"
      end

      # A row whose output the runner cut (max_tool_output_chars): " [cut]",
      # dim, beside the diff one.
      def format_tool_cut_suffix(output_truncated)
        output_truncated ? " #{paint("[cut]", 90)}" : ""
      end

      # A call System 1 allowed once instead of asking: " · auto-allowed
      # (System 1, p=0.97)", or "(you asked, p=0.97)" when the user's message
      # asked for it, yellow, from the activity's guardrail (symbol or
      # string keys: live, snapshot). Any other guardrail data adds nothing.
      def format_tool_guardrail_suffix(guardrail)
        return "" unless guardrail.is_a?(Hash)

        get = ->(key) { guardrail[key] || guardrail[key.to_s] }
        return "" unless get.call(:decided_by) == "system one"

        who, p_value = get.call(:via) == "message" ? ["you asked", get.call(:asked_p)] : ["System 1", get.call(:p)]
        detail = p_value.nil? ? who : format("%s, p=%.2f", who, p_value.to_f)
        " #{paint("\u00b7 auto-allowed (#{detail})", 33)}"
      end

      # Prompt labels by the sender's client_id, as its ClientId::Sender row
      # gives them: a whole id, or a prefix (ending in ":") it starts with
      # (turn_events.js CLIENT_LABELS; spec/shared/labels_matrix.json); nil
      # for a row labelled as no sender is.
      CLIENT_LABELS = ClientId::ROWS.to_h { |row| [row.match, row.label] }.freeze
      # A client id chi doesn't know: not the user (ClientId.human?).
      AUTOMATIC_LABEL = ClientId::UNKNOWN.label

      # Who sent a line, by its client_id: its row's label (the whole id or
      # its longest prefix), a turn an attached context source started
      # (context:<name>) as "context <name> changed", a peer's message's
      # (peer:<name>) as "peer <name>", a finished background
      # task's (task:<id>) as "task <id8> finished", AUTOMATIC_LABEL for an
      # id chi doesn't know; +fallback+ for none (the user's own) and for a
      # row labelled as none (ClientId::FIRST_PROMPT, CARD_ANSWER).
      def client_label(client_id, fallback = "user")
        return fallback unless client_id

        id = client_id.to_s
        case ClientId.origin(id)
        when "context"
          name = id.delete_prefix(ClientId::CONTEXT_PREFIX)
          return "context #{name} changed" unless name.empty?
        when "task"
          task = id.delete_prefix(ClientId::TASK_PREFIX)
          return "task #{Tools::TaskRecord.short_id(task)} finished" unless task.empty?
        when "schedule"
          return "schedule"
        when "agent"
          return "agent #{ClientId.agent_name(id)}"
        when "peer"
          return "peer #{ClientId.peer_name(id)}"
        when "session"
          return "session #{ClientId.session_name(id)}"
        when "forward"
          return "forwarded #{ClientId.forward_name(id)}"
        end

        ClientId.sender(id).label || fallback
      end

      # "web> <prompt>": a prompt, labelled by who sent it; nil: the label
      # alone. A participant's (+author+ "p:<id>") is led by their name in
      # their colour: "Alex ▸ invited> <prompt>" (#participant_prefix).
      def prompt_line(client_id, prompt, author: nil, author_name: nil)
        prefix = participant_prefix(author, author_name)
        "#{prefix}#{paint("#{client_label(client_id)}>", 35)}#{" #{prompt}" unless prompt.nil?}"
      end

      # A participant's own colour: one of these, the same for their id
      # wherever it is drawn.
      PARTICIPANT_COLOURS = [36, 33, 32, 34, 96, 93].freeze

      # "Alex ▸ ", painted in +author+'s colour; "" for the owner (no
      # author). The name cleaned as everywhere (ParticipantName: one line,
      # no control characters), the id when it has none.
      def participant_prefix(author, name)
        return "" unless Speaker.participant_author?(author)

        id = Speaker.participant_id(author)
        "#{paint("#{participant_display_name(id, name)} ▸", participant_colour(id))} "
      end

      # +name+ cleaned (ParticipantName), or +id+ when nothing is left.
      def participant_display_name(id, name)
        clean = ParticipantName.clean(name)
        clean.empty? ? ParticipantName.clean(id) : clean
      end

      def participant_colour(id) = PARTICIPANT_COLOURS[id.to_s.sum % PARTICIPANT_COLOURS.size]

      # "participants> Alex joined (p_1a2b3c4d)" and "participants> Bo left:
      # their link was revoked" (or expired): a :participants_changed
      # event's lines, one per participant.
      def participants_change_lines(joined, left)
        label = paint("participants>", 35)
        lines = Array(joined).map do |row|
          "#{label} #{participant_name_text(row)} joined (#{ParticipantName.clean(row[:id])})"
        end
        lines + Array(left).map do |row|
          "#{label} #{participant_name_text(row)} left: their link #{row[:reason] == "revoked" ? "was revoked" : "expired"}"
        end
      end

      # A participant row's name ({id:, name:}) in their colour.
      def participant_name_text(row) = paint(participant_display_name(row[:id], row[:name]), participant_colour(row[:id]))

      # "delegate report> 3f2a1c9e answered: <the reply's first line>": a
      # delegate child's report (ChildReports) merged into the turn.
      def report_line(report)
        id = report[/\Asession: (\S+)/, 1].to_s[0, 8]
        status = report[/^status: (.*)$/, 1]
        rest = report.split("\n").drop(2).reject { |line| line.strip.empty? || line == "---" }.first.to_s
        rest = "#{rest[0, STEER_PREVIEW - 1]}…" if rest.length > STEER_PREVIEW
        "#{paint("#{CLIENT_LABELS[ClientId::CHILD_PREFIX]}>", 35)} #{[id, status].compact.join(" ")}#{": #{rest}" unless rest.empty?}"
      end

      # The last prompt as a join shows it: a delegate report (a wake
      # turn's) as the child's lines, a participant's with their name (the
      # one saved with it), a visitor's opener (saved with its sender's id,
      # Steer::OPENER_HEADERS) by that sender, anything else as the user's.
      def join_prompt_line(message)
        source = message[:source].to_s
        content = message[:content].to_s
        author = Speaker.sender_author(message[:author])
        return prompt_line(ClientId::PARTICIPANT_PREFIX, content, author: author, author_name: message[:author_name]) if author
        return prompt_line(source, content) if Steer.opener_header(message)
        return prompt_line(nil, content) unless source == Speaker::DELEGATE_REPORT

        content.split(/\n\n(?=session: )/).map { |report| report_line(report) }.join("\n")
      end

      # "reminder: a, b": the reminders a turn runs for (names or hashes).
      def reminder_line(reminders)
        names = Array(reminders).filter_map { |r| r.is_a?(Hash) ? r[:name] : r }
        names.empty? ? "reminder" : "reminder: #{names.join(", ")}"
      end

      CONTEXT_NOTE_PREVIEW = 60

      # "note from slack: <first line>", cut to one line. A peer's answer
      # (+peer+, the note's peer hash) reads "Claude answered · <summary>".
      def context_note_line(label, text, peer = nil)
        peer = peer.transform_keys(&:to_s) if peer.is_a?(Hash)
        summary = peer && peer["summary"].to_s.strip.split("\n").first.to_s
        who = peer && (peer["label"] || peer["peer"]).to_s.strip
        return context_note_preview("#{who} answered \u00b7 ", summary) if summary && !summary.empty? && !who.empty?

        context_note_preview("note from #{label || "?"}: ", text)
      end

      def context_note_preview(prefix, text)
        lines = text.to_s.strip.split("\n")
        first = lines.first.to_s
        if first.length > CONTEXT_NOTE_PREVIEW
          first = "#{first[0, CONTEXT_NOTE_PREVIEW - 1]}\u2026"
        elsif lines.size > 1
          first += " \u2026"
        end
        paint("#{prefix}#{first}", 2)
      end

      # A tool call from the snapshot: it has no action text, only the tool.
      def snapshot_tool_line(part)
        status = part[:status].to_s
        "#{paint("tool>", 36)} #{part[:tool]}#{tool_params_suffix(part)}: #{paint(status, status_color(status))}" \
          "#{format_tool_image_suffix(part[:images])}#{format_tool_diff_suffix(part[:diff])}#{format_tool_cut_suffix(part[:output_truncated])}"
      end

      # A card (Engine#show_card) as a framed block: the title and its
      # source, the body as wrapped plain text (no terminal markdown), and
      # one `→ <command>` line per action, the label after it when it says
      # more. +updated+: a card shown again under its id.
      # @param card [Hash] title:, source:, body:, level:, actions:, rows:
      # @param width [Integer, nil] columns (#card_width by default)
      def card_block(card, updated: false, width: nil)
        width = [(width || card_width).to_i, 24].max
        rail = paint("│", 90)
        title = card[:title].to_s
        title += " (updated)" if updated
        source = card[:source].to_s
        head = paint("┌ #{title}", card[:level].to_s == "warn" ? 33 : 1)
        head += paint(" · #{source}", 90) unless source.empty?
        lines = [head]
        wrap_plain(strip_markdown(card[:body].to_s), width - 2).each { |line| lines << (line.empty? ? rail : "#{rail} #{line}") }
        actions = Array(card[:actions])
        Array(card[:rows]).each_with_index do |row, index|
          lines << "#{rail} #{[row[:title], row[:sub]].map(&:to_s).reject(&:empty?).join(" · ")}"
          actions.select { |action| action[:row] == index }.each { |action| lines.concat(card_action_lines(action, rail, "  ")) }
        end
        actions.reject { |action| action[:row] }.each { |action| lines.concat(card_action_lines(action, rail)) }
        lines << paint("└", 90)
        lines.join("\n")
      end

      # One action's lines: `→ <command>`, the label after it when it says
      # more (+indent+: a row's).
      def card_action_lines(action, rail, indent = "")
        return card_url_lines(action, rail) if action[:url] && !action[:command]

        command = action[:command].to_s
        label = action[:label].to_s
        line = "#{rail} #{indent}#{paint("→ #{command}", 36)}"
        line += paint("  #{label}", 90) unless label.empty? || label == command
        [line]
      end

      # A url action: "→ <label>" on the rail, then the address on its own
      # line with no rail, no paint and no wrapping by chi, so a terminal's
      # own click or a copy gets the whole address. One that isn't http(s)
      # (Plugin::Card checks it; a saved card isn't rebuilt) prints nothing.
      def card_url_lines(action, rail)
        url = action[:url].to_s.strip
        return [] unless RefAction.http_url?(url, max: Plugin::Card::MAX_URL)

        ["#{rail} #{paint("→ #{action[:label]}", 36)}", url]
      end

      # A card body's markdown made plain, cheaply (there is no terminal
      # markdown): **x** and __x__ are x, backticks and code fences go, and
      # so do headings' #s. Lists stay as they are.
      def strip_markdown(text)
        text.gsub(/^[ \t]*```.*(?:\n|\z)/, "")
            .gsub(/^[ \t]{0,3}\#{1,6}[ \t]+/, "")
            .gsub(/\*\*(.+?)\*\*/, '\1')
            .gsub(/__(.+?)__/, '\1')
            .delete("`")
      end

      # The columns a card is wrapped to: the terminal's (a view with a
      # surface asks it).
      def card_width
        surface = instance_variable_defined?(:@screen) ? @screen : instance_variable_get(:@surface)
        surface.respond_to?(:columns) ? surface.columns : (IO.console&.winsize&.last || 80)
      end

      # +text+ wrapped at word boundaries to +width+ columns, its own line
      # breaks kept (a blank line stays blank), a word longer than a line
      # split. Trailing blank lines dropped.
      def wrap_plain(text, width)
        width = [width, 8].max
        lines = text.gsub("\r\n", "\n").rstrip.split("\n", -1).flat_map do |raw|
          raw = raw.rstrip
          next [""] if raw.empty?

          indent = raw[/\A */]
          out = []
          line = +""
          raw.split(/ +/).reject(&:empty?).each do |word|
            while word.length > width - indent.length
              out << "#{indent}#{line}".rstrip unless line.empty?
              line = +""
              out << "#{indent}#{word[0, width - indent.length]}"
              word = word[(width - indent.length)..]
            end
            if !line.empty? && indent.length + line.length + 1 + word.length > width
              out << "#{indent}#{line}"
              line = +""
            end
            line << (line.empty? ? word : " #{word}")
          end
          out << "#{indent}#{line}" unless line.empty?
          out
        end
        text.strip.empty? ? [] : lines
      end

      # ── Turn ends: one set of words for a one-shot, attached mode and the
      # web (timing.js cancelLineText, format.js failedTurnText) ──────────

      # A cancel's reason as the UIs name it (anything else as it is);
      # spec/shared/labels_matrix.json pins it for both.
      CANCEL_REASONS = { "ctrl_c" => "Ctrl-C", "user" => "stopped", "hook" => "by a hook", "worker_stopped" => "worker stopped",
                         "session_stopped" => "session stopped" }.freeze
      # A canceled turn's mark: a stop someone chose (Ctrl-C, Stop, a hook),
      # not an error's ✕ (timing.js STOP_MARK; the labels matrix pins it).
      STOP_MARK = "■"
      # Under a canceled prompt turn (a canceled continue is back where it
      # started): its partial progress stays in the conversation.
      ROLLBACK_HINT = "partial progress kept; !rollback restores the pre-turn state"

      # "■ turn canceled (Ctrl-C) · 3.1s"; a hook's stop that names who
      # (+by+, turn_canceled's cancelled_by): "■ turn stopped by loop-guard"
      def turn_canceled_line(reason, duration_ms, by: nil)
        if reason.to_s == "hook" && !by.to_s.empty?
          return "#{paint(STOP_MARK, 33)} turn stopped by #{by}#{turn_duration_suffix(duration_ms)}"
        end

        label = reason.to_s.empty? ? nil : CANCEL_REASONS.fetch(reason.to_s, reason.to_s)
        "#{paint(STOP_MARK, 33)} turn canceled#{" (#{label})" if label}#{turn_duration_suffix(duration_ms)}"
      end

      # "✕ turn failed: <summary> · 2.0s"
      def turn_failed_line(detail, duration_ms)
        "#{paint("✕", 31)} turn failed: #{detail}#{turn_duration_suffix(duration_ms)}"
      end

      # A dim, indented line under a turn's end: what became of its prompt.
      def turn_end_hint(text) = "  #{paint(text, 90)}"

      def turn_duration_suffix(duration_ms)
        duration_ms.nil? ? "" : " · #{format_elapsed_duration(duration_ms)}"
      end

      # "87 tok/s", "1.9k tok/s"; "~64 tok/s" for an estimate; "" without a
      # speed. The web says the same (ctx.js speedText;
      # spec/shared/labels_matrix.json).
      def speed_text(tps, source)
        value = tps.to_f
        return "" unless value.positive?

        number = value >= 1000 ? "#{format("%.1f", (value / 100).round / 10.0)}k" : value.round.to_s
        "#{"~" if source.to_s == "estimate"}#{number} tok/s"
      end

      # The prompt files (absolute paths) named as the prompt names them:
      # relative to this checkout's top, else with ~; nil with none.
      def prompt_files_text(paths)
        list = Array(paths).map(&:to_s).reject(&:empty?)
        return nil if list.empty?

        top = MemoryPaths.work_tree_root(Dir.pwd)
        list.map { |path| PromptFiles.display_path(path, top: top) }.join(", ")
      end

      # "~3.4k tokens in this session's prompt (system 2.0k, project 1.4k)":
      # the memory indexes the session's prompt holds (the snapshot's
      # memory_index, symbol or string keys); "" without one. As ctx.js
      # memoryIndexText (spec/shared/labels_matrix.json).
      def memory_index_text(block)
        return "" unless block.is_a?(Hash)

        scopes = %w[system project].filter_map do |scope|
          figures = block[scope] || block[scope.to_sym]
          # both-keys: the worker's own summary has symbols, the attached terminal's comes as JSON
          tokens = figures.is_a?(Hash) ? (figures["tokens"] || figures[:tokens]) : nil
          [scope, tokens.to_i] if tokens.is_a?(Numeric)
        end
        return "" if scopes.empty?

        count = ->(tokens) { MemoryIndex::Size.count_text(tokens) }
        "~#{count.call(scopes.sum(&:last))} tokens in this session's prompt " \
          "(#{scopes.map { |scope, tokens| "#{scope} #{count.call(tokens)}" }.join(", ")})"
      end

      # "$0.42"; a cost under a cent keeps four decimals ("$0.0012"); "~$0.12"
      # for an estimate (hosts.<name>.models prices); "" for none. As ctx.js
      # costText.
      def cost_text(cost, estimate: false)
        value = cost.to_f
        return "" unless value.positive?

        "#{"~" if estimate}#{value >= 0.01 ? format("$%.2f", value) : format("$%.4f", value)}"
      end

      # /stats' cost: the reported part and the estimated one, each when present.
      # +price_host+ names the host whose hosts.<name>.models prices the
      # estimate came from (Engine#stats_snapshot; nil from an older worker).
      # +per_model+: the session ran on several models (model_segments), each
      # priced from its own host's prices.
      def stats_cost_text(tokens, price_host: nil, per_model: false)
        reported = cost_text(tokens[:cost_sum])
        estimated = cost_text(tokens[:cost_estimate_sum], estimate: true)
        return nil if reported.empty? && estimated.empty?
        return "#{reported} (this session only)" if estimated.empty?

        source = if per_model then "each model's host prices"
                 elsif price_host.to_s.empty? then "configured prices"
                 else "hosts.#{price_host}.models prices"
                 end
        estimate = "#{estimated} from #{source}"
        "#{reported.empty? ? estimate : "#{reported} reported + #{estimate}"} (this session only)"
      end

      private

      # The recap shown on return: dim, one "recap>" block, with the local
      # time it was written ("recap 14:32>") when known, noting how many
      # turns came since.
      # @param at [String, nil] its created_at (an ISO time, any offset)
      def recap_block(text, turns_since: 0, at: nil)
        n = turns_since.to_i
        note = if n == 1 then " (before the last turn)"
               elsif n > 1 then " (before the last #{n} turns)"
               else ""
               end
        clock = MessageTime.clock(at)
        head = clock ? "recap #{clock}#{note}>" : "recap#{note}>"
        text.to_s.strip.lines.map(&:chomp).each_with_index.map do |line, i|
          paint(i.zero? ? "#{head} #{line}" : line, 90)
        end.join("\n")
      end

      # A quiet gap's divider (MessageTime.gap_line, GapClock#join_line): dim.
      def gap_divider(text) = paint(text, 2)

      RECAP_OFF_TEXT = "recap is off (recap: false in config.yml, or SAMAGOTCHI_RECAP_ENABLED=false; /recap on turns it on here)"
      # Off by the session's own recap.enabled (/recap off, --set recap.enabled=false).
      RECAP_SESSION_OFF_TEXT = "recap is off for this session (/recap on turns it on, /recap default goes back to config.yml)"

      # What /recap says (attached mode's words): the saved
      # recap, then what came of asking for a new one.
      # @param saved [Hash, nil] {text:, turns_since:}
      # @param request [Symbol, String, nil] IdleRecap#request_now's answer
      # @param session_off [Boolean] off by the session's own setting
      def recap_command_text(enabled:, saved: nil, request: nil, min_user_turns: nil, session_off: false)
        return session_off ? RECAP_SESSION_OFF_TEXT : RECAP_OFF_TEXT unless enabled

        saved = saved&.transform_keys(&:to_sym)
        lines = []
        lines << recap_block(saved[:text], turns_since: saved[:turns_since], at: saved[:created_at]) if saved
        lines << case request&.to_sym
                 when :started, :in_flight then "writing a recap…"
                 when :nothing_new then saved ? "(nothing new since this recap)" : "no recap yet: nothing to recap"
                 when :too_short then "no recap yet: it needs at least #{min_user_turns} user turns"
                 when :busy then saved ? nil : "no recap yet: a turn is running; one is written once the session is idle"
                 when :failed then "(could not ask for a recap)"
                 end
        lines.compact.join("\n")
      end

      # ── The status line (attached mode's idle one) ───────────────────────

      # status.line: off hides it.
      STATUS_LINE_OFF = "off"

      def status_line_enabled?
        value = Samagotchi::Config.get("status.line").to_s.strip.downcase
        !(value.empty? || value == STATUS_LINE_OFF || value == "0" || value == "false")
      end

      # @return [Array<String>] the "status> a | b" row, cut to +width+
      def status_rows(segments, width)
        return [] if segments.empty? || width <= 0

        row = cap_preview_text("status> #{segments.join(" | ")}", width)
        [color_output? ? paint(row, 90) : row]
      end

      # Longest asked-for name the status line keeps next to a served one.
      STATUS_ASKED_MAX = 24

      # +served+ / +served_for+: the model the server said it served for the
      # name asked (see Engine#served_model); shown first when it's another
      # model, unless +expected+ (the host's served: names it).
      # +model_served+: a served model's id now (main:served·<id>).
      # +model_alias+: the name the session uses for its resolved ref.
      def status_model_text(model, default_model, served: nil, served_for: nil, expected: false, model_served: nil, model_alias: nil)
        name = model_alias && model_alias != model ? "#{model_alias} (#{model})" : model
        if !expected && ServedModel.differs?(served_for, served)
          asked = name.to_s.length > STATUS_ASKED_MAX ? "#{name.to_s[0, STATUS_ASKED_MAX - 1]}…" : name
          return "model=#{served} (served; asked #{asked})"
        end
        shown = model_served ? "#{name}·#{model_served}" : name
        default_alias = model_alias && default_model && model_alias.casecmp?(default_model)
        return "model=#{shown}" if default_model.nil? || model == default_model || default_alias

        "model=#{shown} (default: #{default_model})"
      end

      # @param estimate [Hash, nil] the kernel's estimate ({est_pct:, bucket:})
      def status_context_text(estimate: nil)
        return "" unless estimate.is_a?(Hash)

        pct = format("%.1f", estimate[:est_pct].to_f)
        bucket = estimate[:bucket].to_s
        return "ctx=#{pct}%" if bucket.empty?

        "ctx=#{pct}% (#{bucket})"
      end

      # @param label [String] "mem" for the used memories, "muted" for the
      #   session's --mute list
      def status_memory_text(names, limit, label: "mem")
        names = Array(names)
        return "" if names.empty?

        visible = names.first(limit)
        suffix = names.length > visible.length ? ", +#{names.length - visible.length}" : ""
        "#{label}: #{visible.join(", ")}#{suffix}"
      end

      # +text+ cut to +width+ with an ellipsis, at a word (or a " | "
      # between segments) when one ends in the second half, so the row never
      # stops mid-word (a plain surface prints it as is).
      def cap_preview_text(text, width)
        return "" if width <= 0

        value = text.to_s
        return value if value.length <= width
        return value[0, width] if width < 2

        cut = value[0, width - 1]
        space = cut.rindex(" ")
        cut = cut[0, space] if space && space >= width / 2
        "#{cut.sub(/[\s,;:|·-]+\z/, "")}…"
      end

      public

      # What each participant's turns and the side requests they
      # caused cost the owner: "Alex $0.42 (3 turns), Kim $0.10 (1 turn)";
      # nil when none spent any.
      def participants_spend_text(rows)
        return nil unless rows.is_a?(Hash) && !rows.empty?

        rows.map do |author, row|
          name = row[:name].to_s.empty? ? Speaker.participant_id(author) : row[:name]
          turns = row[:turns].to_i
          format("%<name>s $%<cost>.2f (%<turns>d turn%<s>s)", name: name, cost: row[:cost].to_f, turns: turns,
                                                               s: turns == 1 ? "" : "s")
        end.join(", ")
      end

      # Render the analytics snapshot as a compact, user-facing report. Raw event
      # logs (debug-only) are intentionally excluded; this surface is for /stats
      # and `chi sessions stats` (the module function above).
      def format_session_metrics(snapshot)
        return "(no metrics yet)" unless snapshot.is_a?(Hash)

        tokens = snapshot[:tokens] || {}
        token_src_label = case tokens[:source]
                          when "server" then "server-reported"
                          when "estimate" then "estimated (chars/4)"
                          when "mixed" then "server-reported, some estimated"
                          else "n/a"
                          end

        lines = []
        # A served model (main:served): the id it runs on now; the segments
        # below are per id.
        lines << "model:            #{snapshot[:served_ref]} (now #{snapshot[:model_served]})" if snapshot[:model_served]
        lines << "turns:            #{snapshot[:turns]}"
        lines << "tool calls:       #{snapshot[:tool_calls_total]} (#{snapshot[:tool_errors]} errors)"
        unless snapshot[:tool_calls_by_tool].to_a.empty?
          by_tool = snapshot[:tool_calls_by_tool].sort_by { |_k, v| -v }
          lines << "  by tool:        #{by_tool.map { |k, v| "#{k}=#{v}" }.join(", ")}"
        end
        unless snapshot[:tool_calls_aliased].to_a.empty?
          aliased = snapshot[:tool_calls_aliased].sort_by { |_k, v| -v }
          lines << "  called as:      #{aliased.map { |k, v| "#{k}=#{v}" }.join(", ")}"
        end
        lines << "iterations:       #{snapshot[:iterations_total]}"
        segments = Array(snapshot[:model_segments])
        if segments.size >= 2
          lines.concat(models_block_lines(segments, snapshot[:turns], tokens, token_src_label))
        else
          # Summed over every request: each prompt is sent in full again.
          lines << "tokens in/out:    #{tokens[:prompt_sum].to_i}/#{tokens[:completion_sum].to_i} (all requests, #{token_src_label})" \
                   "#{token_breakdown_text(tokens)}"
        end
        speed = stats_speed_text(tokens, last_model: segments.size >= 2 ? last_speed_label(segments) : nil)
        lines << "speed:            #{speed}" if speed
        cost = stats_cost_text(tokens, price_host: snapshot[:price_host], per_model: segments.size >= 2)
        lines << "cost:             #{cost}" if cost
        # The side requests, never in the totals above.
        side = side_requests_text(snapshot[:side])
        lines << "side requests:    #{side} (not in the totals above)" unless side.empty?
        participants = participants_spend_text(snapshot[:spend_by_author])
        lines << "participants:     #{participants} (in the totals above)" if participants
        lines << "gen latency (ms): #{snapshot[:gen_latency_ms]}"
        lines << "cancellations:    #{snapshot[:cancellations]}"
        lines << "retries:          #{snapshot[:retries]}"
        # A looped session: loop-guard's cuts, or thinking that ran to the cap.
        lines << "thinking cuts:    #{snapshot[:cuts].to_i}"
        lines << "output cap hits:  #{snapshot[:capped].to_i}"
        # Claude 5.x: replayed thinking a prefix change made the API drop.
        dropped = snapshot[:thinking_dropped].to_i
        lines << "thinking dropped: #{dropped} blocks (preserved-thinking recovery)" if dropped.positive?
        context = snapshot[:context] || {}
        if context[:used_tokens]
          pct = context_pct_text(context, snapshot[:llm_context])
          lines << "context used:     #{context[:used_tokens]} tokens#{pct}"
        end
        lines << "context window:   #{context[:window_tokens]} tokens (#{context[:window_source]})" if context[:window_tokens]
        lines << "last cache miss:  #{cache_miss_text(snapshot[:cache_miss])}" if snapshot[:cache_miss]
        lines << "prompt profile:   #{snapshot[:profile]} (#{snapshot[:profile_source]})" if snapshot[:profile]
        memory_index = memory_index_text(snapshot[:memory_index])
        lines << "memory index:     #{memory_index}" unless memory_index.empty?
        # The model notes the session's prompt carried (Engine#prompt_notes).
        notes = PromptNote.text(snapshot[:prompt_notes])
        lines << "model notes:      #{notes}" unless notes.empty?
        # The files whose text is in the prompt (SystemPrompt#prompt_files).
        files = prompt_files_text(snapshot[:prompt_files])
        lines << "prompt files:     #{files}" if files
        # The plugins' prompt sections it holds (chi.prompt_section): name (bundle).
        sections = Array(snapshot[:prompt_sections]).map { |item| "#{item[:name]} (#{item[:bundle]})" }
        lines << "prompt sections:  #{sections.join(", ")}" unless sections.empty?
        # The toolkit's prompt text (Engine#stats_snapshot's kit_prompt).
        if (kit = snapshot[:kit_prompt])
          lines << "kit prompt:       #{kit[:kit]} (~#{kit[:tokens]} tokens)"
        end
        llm_context = llm_context_stats_text(snapshot[:llm_context])
        lines << "llm context:      #{llm_context}" if llm_context
        thinking = setting_stats_text(snapshot[:thinking])
        lines << "thinking:         #{thinking}" if thinking
        # A chat host's only: a native one ignores it (the summary is nil).
        history = setting_stats_text(snapshot[:reasoning_history])
        lines << "reasoning history: #{history}" if history
        # The session's own settings (chi --set; JSON keys from a worker).
        settings = snapshot[:settings]
        lines << "settings:         #{SessionConfig.text(settings)}" if settings.is_a?(Hash) && !settings.empty?
        if snapshot[:served_model]
          asked = snapshot[:served_model_for]
          differs = !snapshot[:served_expected_by] && ServedModel.differs?(asked, snapshot[:served_model])
          note = differs ? " (asked for #{asked})" : ""
          lines << "served model:     #{snapshot[:served_model]}#{note}"
        end
        lines.join("\n")
      end

      private

      # " (25.0% of the 64000 budget)" when the session's llm_context budget
      # is set and smaller than the window, else " (12.5%)": the live meter
      # counts against the smaller of the two (ContextStatus#counted_against),
      # and so does this. The summary is Explained#summary (symbol or string
      # keys: the attached TUI's come as JSON); "" when there is no window.
      def context_pct_text(context, llm_context)
        window = context[:window_tokens].to_i
        return "" unless window.positive?

        summary = llm_context.is_a?(Hash) ? llm_context : {}
        # both-keys: the worker's own summary has symbols, the attached terminal's comes as JSON
        budget = summary[:budget_tokens] || summary["budget_tokens"]
        budget = nil unless budget.is_a?(Numeric) && budget.positive?
        used = context[:used_tokens] * 100.0
        return format(" (%.1f%%)", used / window) unless budget && budget < window

        format(" (%.1f%% of the %d budget)", used / budget, budget)
      end

      # What a cache miss's +at+ and +why+ (ReprefillMeter) say in /stats.
      CACHE_MISS_PLACES = { "model" => "model changed", "tools" => "tools changed", "system" => "system prompt changed",
                            "thinking" => "thinking level changed", "history" => "history changed" }.freeze
      CACHE_MISS_REASONS = {
        "model" => "/model", "served" => "the host serves another model", "profile" => "prompt profile", "toolkit" => "toolkit",
        "participants" => "participants", "plugin" => "a plugin", "reload" => "/reload", "layers" => "LLM context layers",
        "thinking" => "thinking level", "new_worker" => "new worker", "new_version" => "another chi version",
        "old_thinking" => "old thinking dropped", "old_images" => "old images left out"
      }.freeze

      # "12-21 18:57, by chi: tools changed (LLM context layers), 347k tokens
      # read again" for /stats (ReprefillMeter#last_miss; the attached TUI's
      # comes as JSON).
      def cache_miss_text(miss)
        at = Time.parse(miss[:time]).localtime.strftime("%m-%d %H:%M")
        again = "#{rounded_tokens(miss[:prompt] - miss[:cached])} tokens read again"
        case miss[:by].to_s
        when "chi"
          why = Array(miss[:why]).map { |word| CACHE_MISS_REASONS.fetch(word.to_s, word) }
          "#{at}, by chi: #{CACHE_MISS_PLACES[miss[:at].to_s]}#{" (#{why.join(", ")})" unless why.empty?}, #{again}"
        when "server"
          "#{at}, by the server#{cache_pause_text(miss[:idle_s])}: chi kept about #{rounded_tokens(miss[:kept_est])} tokens, " \
          "#{rounded_tokens(miss[:cached])} were reused"
        else "#{at}, first request of a new worker, the prompt's head was the same, #{again}"
        end
      end

      # " after a 21 min pause", "" under a minute.
      def cache_pause_text(seconds)
        return "" if seconds < 60

        pause = seconds < 3_600 ? "#{seconds / 60} min" : "#{seconds / 3_600} h"
        " after #{pause.match?(/\A(8|11 |18 )/) ? "an" : "a"} #{pause} pause"
      end

      def rounded_tokens(count) = count >= 1000 ? "#{(count / 1000.0).round}k" : count.to_s

      # "stale,forget (the session); apply turn_end (models: x); budget
      # 64000 (the session)" for /stats (Explained#summary; symbol or
      # string keys, the attached TUI's come as JSON); nil without one.
      def llm_context_stats_text(summary)
        return nil unless summary.is_a?(Hash)

        get = ->(key) { summary[key] || summary[key.to_s] }
        budget = get.call(:budget_tokens) ? "#{get.call(:budget_tokens)} tokens" : "off"
        "#{get.call(:strategy)} (#{get.call(:strategy_where)}); apply #{get.call(:apply)} (#{get.call(:apply_where)}); " \
          "budget #{budget} (#{get.call(:budget_where)})"
      end

      # "low (session)", "default" for /stats (SettingExplained#summary:
      # thinking, reasoning_history; symbol or string keys, the attached
      # TUI's come as JSON); nil without one.
      def setting_stats_text(summary)
        return nil unless summary.is_a?(Hash)

        # both-keys: the worker's own summary has symbols, the attached terminal's comes as JSON
        level = summary[:level] || summary["level"]
        source = summary[:source] || summary["source"] # both-keys: as above
        source ? "#{level} (#{source})" : level
      end

      # ", cached 4864 (93%), cache writes 312, re-prefilled 2100, reasoning
      # 212" for the tokens line; the counts a server didn't report are left
      # out (re-prefilled: SessionMetrics' reprefill_sum).
      def token_breakdown_text(tokens)
        cached = tokens[:cached_sum].to_i
        reasoning = tokens[:reasoning_sum].to_i
        prompt = tokens[:prompt_sum].to_i
        text = +""
        text << ", cached #{cached} (#{(cached * 100.0 / prompt).round}%)" if cached.positive? && prompt.positive?
        text << ", cache writes #{tokens[:cache_write_sum].to_i}" if tokens[:cache_write_sum].to_i.positive?
        text << ", re-prefilled #{tokens[:reprefill_sum].to_i}" if tokens[:reprefill_sum].to_i.positive?
        text << ", reasoning #{reasoning}" if reasoning.positive?
        text
      end

      # "87 tok/s out, 1.9k tok/s prompt (last, server), avg 81 tok/s", or nil
      # before a generation had a speed. The prompt (prefill) speed only when
      # the server reported it. +last_model+: the model the last speed came
      # from, named when the session ran on several.
      def stats_speed_text(tokens, last_model: nil)
        last = tokens[:last_decode_tps]
        return nil unless last

        source = tokens[:tps_source].to_s
        text = "#{speed_text(last, source)} out"
        text << ", #{speed_text(tokens[:last_prefill_tps], "server")} prompt" if tokens[:last_prefill_tps]
        text << " (last, #{source}#{", #{last_model}" if last_model})"
        text << ", avg #{speed_text(tokens[:avg_decode_tps], source)}" if tokens[:avg_decode_tps]
        text
      end

      def format_elapsed_duration(duration_ms)
        duration_ms = duration_ms.to_f
        return "" if duration_ms.negative?
        return "#{duration_ms.round}ms" if duration_ms < 500

        seconds = duration_ms / 1000
        return "#{seconds.round(1)}s" if seconds < 10
        return "#{seconds.round}s" if seconds < 60

        total_seconds = seconds.round
        "#{total_seconds / 60}m #{format("%02d", total_seconds % 60)}s"
      end

      def paint(text, code)
        return text unless color_output?

        "\e[#{code}m#{text}\e[0m"
      end

      def color_output?
        return false unless $stdout.tty?
        return false if ENV.key?("NO_COLOR")

        ENV.fetch("TERM", "") != "dumb"
      end
    end
  end
end
