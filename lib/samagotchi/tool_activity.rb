# frozen_string_literal: true

require "json"
require_relative "log"
require_relative "command_steps"
require_relative "tool_view"
require_relative "tool_names"
require_relative "tools/registry"
require_relative "tools/builtin_calls"
require_relative "task_files"
require_relative "tools/forget_outputs"
require_relative "tools/objectives_tool"

module Samagotchi
  # The one-line summary of a tool call that the UIs show ("reading file",
  # path="…", ok/error/blocked). Both loops and ToolHost#dispatch build it
  # from here. The built-ins have their own words below; any other tool in
  # the given Tools::Registry gets its entry's label and preview, or
  # "calling tool" and its arguments as key=value.
  module ToolActivity
    TOOL_ACTIVITY_PREVIEW_LIMIT = 80

    module_function

    # A saved tool output's leading "ran as: …" line (ToolRunner#changed_call_line) and "[tool]" lead (the
    # shape of ToolResponse::LEAD), which the live status never sees: it reads the tool's own result.
    SAVED_LEAD = /\A(?:ran as: [^\n]*\n)?\[[^\]\s]+\](?:\n| |\z)/

    # A saved output (what the model got) as the tool's own text, for tool_activity_status.
    # Without a "[tool]" lead (an older or hand-made output) it stays as it is.
    def saved_result_text(output) = output.to_s.sub(SAVED_LEAD, "")

    # A call the guardrails denied, as its saved text reads after the
    # "[tool]" lead (ToolRunner#denied, Guardrails::Verdict#deny_text): a
    # rule's or hook's deny, a legacy hook veto, or the user or a parent agent
    # declining (or cancelling) the approval, or nobody answering it.
    GUARDRAIL_DENIED = /\AError:[ ](?:(?:denied|blocked)[ ]by[ ]guardrail\b|
                                  (?:The[ ](?:(?:user|parent[ ]agent)[ ]declined[ ]this[ ]call|approval[ ]was[ ]cancelled)|
                                     Nobody[ ](?:answered[ ]this[ ]approval|is[ ]answering[ ]in[ ]this[ ]turn))\b.*?[ ]It[ ]needed[ ]approval[ ]\()/mx

    # Whether a saved result text (#saved_result_text) is a guardrail's
    # deny: "blocked" as live (its activity's status), not "error", for a
    # call with no saved tool record.
    def guardrail_denied?(text) = text.to_s.scrub.match?(GUARDRAIL_DENIED)

    NOBODY_ANSWERED = /\AError: Nobody (?:answered this approval|is answering in this turn)\b/
    NOBODY_ANSWERED_QUESTION = /\A\{"unanswered":true\b/

    # Whether a saved result text (#saved_result_text) is an approval's, or
    # the model's question's, that nobody answered (Guardrails::Approval.settle,
    # QuestionDesk#request).
    def unanswered?(text, tool_name)
      text = text.to_s.scrub
      return text.match?(NOBODY_ANSWERED_QUESTION) if tool_name == ToolNames::AskUserQuestion::NAME

      text.match?(NOBODY_ANSWERED) && guardrail_denied?(text)
    end

    # @param registry [Tools::Registry, nil] the session's tools
    # @param cwd [String, nil] what a file tool's title is relative to (the
    #   worker runs in its session's working directory)
    def tool_activity_event(tool_name, call, result, registry: nil, cwd: Dir.pwd, surface: nil)
      event = {
        action: tool_activity_action(tool_name, registry: registry, call: call, surface: surface),
        tool: tool_name,
        params: tool_activity_params(tool_name, call, registry: registry, surface: surface),
        status: tool_activity_status(result, tool_name, command: call.is_a?(Hash) ? call[:content] : nil)
      }
      # A grep that found nothing: ok, and the web row says "no match".
      # Not a hand-over: an "exit: 1" in its output tail is the command's.
      if event[:status] == "ok" && tool_name == ToolNames::Execute::NAME && !handed_over?(tool_name, result) &&
         execute_failed?(result.to_s)
        event[:no_match] = true
      end
      title = tool_title(tool_name, call, cwd: cwd)
      event[:title] = title if title
      # The name the model used when an alias ran a built-in (called_as: "bash"
      # for an execute), for a UI that shows it.
      # The tool it was reached through (via: "call_tool", a built-in the
      # toolkit doesn't declare, or one it declares, Tools::BuiltinCalls.reached):
      # not an alias, the model named it.
      called_as, via = Tools::BuiltinCalls.reached(call)
      event[:called_as] = called_as if called_as
      event[:via] = via if via
      # The model's own words for a command, which the TUI's tool line
      # shows in place of the cut params.
      description = command_description(tool_name, call)
      event[:description] = description if description
      event
    end

    def objectives_proposal?(call) = call[:action].to_s.strip.downcase == ToolNames::ObjectivesTool::PROPOSE

    # A move's state=, before note= so a cut can't drop it: the page reads it from
    # the params (the title stays as an older page reads it). None for a
    # proposal, progress or a state the tool refuses.
    def objectives_state_param(call)
      return [] if objectives_proposal?(call)

      state = Tools::ObjectivesTool.state_of(call)
      [ToolNames::ObjectivesTool::BLOCKED, ToolNames::ObjectivesTool::DONE].include?(state) ? ["state=#{preview_tool_param(state)}"] : []
    end

    # An objectives row's words: "O2 note · evidence", or "propose done O2 note".
    def objectives_title(call)
      return "#{ToolNames::ObjectivesTool::PROPOSE} #{call[:change]} #{call[:id]} #{call[:text]} · #{call[:note]}".squeeze(" ") if objectives_proposal?(call)

      "#{call[:id]} #{call[:note]}#{" · #{call[:evidence]}" unless call[:evidence].to_s.strip.empty?}"
    end

    # An execute's description, cut as a row's title; nil for the rest.
    def command_description(tool_name, call)
      return nil unless call.is_a?(Hash) && ToolView::TOOLS.include?(tool_name)

      ToolView.description_title(call)
    end

    # What the call did, for a web row's one line ("edit lib/a.rb", the
    # command without its "cd … &&"): a file tool's path relative to +cwd+
    # when it is under it, a command's description (the model's few words),
    # else its first step and how many more (CommandSteps; its first line
    # when it has no steps), a memory's name, a task tool's task command
    # (task_title); nil for the other tools (a plugin's row keeps its preview, the
    # params). +params+ stays the full key=value line (the TUI, the
    # guardrails).
    def tool_title(tool_name, call, cwd: nil)
      return task_title(tool_name, call, cwd) if TASK_TOOLS.include?(tool_name)

      if [ToolNames::Execute::NAME, ToolNames::TaskCreate::NAME].include?(tool_name)
        title = command_description(tool_name, call) || steps_title(call[:content])
        return title if title
      end

      text = case tool_name
             when ToolNames::Read::NAME, ToolNames::MemoryRead::NAME then call[:content]
             when ToolNames::Write::NAME, ToolNames::Edit::NAME, ToolNames::MemoryWrite::NAME then call[:path]
             when ToolNames::Execute::NAME, ToolNames::TaskCreate::NAME then command_title(call[:content])
             when ToolNames::ObjectivesTool::NAME then objectives_title(call)
             end
      text = text.to_s.strip
      return nil if text.empty?

      case tool_name
      when ToolNames::Read::NAME, ToolNames::Write::NAME, ToolNames::Edit::NAME
        path = relative_path(text, cwd)
        path.length > TOOL_ACTIVITY_PREVIEW_LIMIT ? "…#{path[-(TOOL_ACTIVITY_PREVIEW_LIMIT - 1)..]}" : path
      else
        text = text.gsub(/\s+/, " ")
        text.length > TOOL_ACTIVITY_PREVIEW_LIMIT ? "#{text[0, TOOL_ACTIVITY_PREVIEW_LIMIT - 1]}…" : text
      end
    end

    TASK_TOOLS = [ToolNames::TaskWait::NAME, ToolNames::TaskGet::NAME, ToolNames::TaskStop::NAME].freeze

    # A task_wait / task_get / task_stop row's title: the task's command
    # (its record under +cwd+, the process's directory when nil) as a
    # command's title, and for a wait how long it waits ("npm test · up to
    # 600s"). nil when there is no record: the row keeps its id.
    def task_title(tool_name, call, cwd)
      command = TaskFiles.command_of(call[:content], root: cwd)
      return nil unless command

      suffix = ""
      if tool_name == ToolNames::TaskWait::NAME
        timeout = call[:timeout].to_s.strip
        suffix = " · up to #{timeout.empty? ? ToolNames::TaskWait::TIMEOUT_DEFAULT : timeout.to_i}s"
      end
      room = TOOL_ACTIVITY_PREVIEW_LIMIT - suffix.length
      text = steps_title(command, room) || command_title(command).gsub(/\s+/, " ")
      return nil if text.empty?

      text = "#{text[0, room - 1]}…" if text.length > room
      "#{text}#{suffix}"
    end

    # A leading "cd <dir> &&" / "cd <dir>;" goes: the model's habit, and it
    # eats the line.
    LEADING_CD = /\Acd\s+(?:"[^"]*"|'[^']*'|\S+)\s*(?:&&|;)\s*/

    # "<first step> +N" (N the steps after it), cut to fit +limit+
    # (TOOL_ACTIVITY_PREVIEW_LIMIT); nil when the command has no steps.
    def steps_title(command, limit = TOOL_ACTIVITY_PREVIEW_LIMIT)
      steps = CommandSteps.parse(command)&.steps
      return nil unless steps

      first = steps.first.text.gsub(/\s+/, " ")
      more = steps.size > 1 ? " +#{steps.size - 1}" : ""
      room = limit - more.length
      first = "#{first[0, room - 1]}…" if first.length > room
      "#{first}#{more}"
    end

    def command_title(command)
      line = command.to_s.lines.map(&:strip).find { |l| !l.empty? }.to_s
      line.sub(LEADING_CD, "")
    end

    # +path+ relative to +cwd+ when it is inside it, compared by path
    # components ("/p/app-2" is not inside "/p/app"); else as given.
    def relative_path(path, cwd)
      return path if cwd.to_s.empty? || !path.start_with?("/")

      parts = File.expand_path(path).split("/")
      base = File.expand_path(cwd).split("/")
      return path unless parts.length > base.length && parts[0, base.length] == base

      parts.drop(base.length).join("/")
    end

    # @param call [Hash, nil] the call, for a label that depends on its form
    # @param surface [Tools::ToolSurface, nil] the turn's: a call_tool's
    #   label names the source of the tool it calls (Registry::Index#label_of)
    def tool_activity_action(tool_name, registry: nil, call: nil, surface: nil)
      index = surface&.index
      return index.label_of(call, surface) || "calling tool" if index && call.is_a?(Hash) && tool_name == index.call_name

      case tool_name
      when ToolNames::Execute::NAME then "running command"
      when ToolNames::Read::NAME then "reading file"
      when ToolNames::Write::NAME then "writing file"
      when ToolNames::Edit::NAME then "editing file"
      when ToolNames::MemoryRead::NAME then "reading memory"
      when ToolNames::MemoryWrite::NAME then memory_write_action(call)
      when ToolNames::TaskCreate::NAME then "starting background task"
      when ToolNames::TaskGet::NAME then "checking task"
      when ToolNames::TaskList::NAME then "listing tasks"
      when ToolNames::TaskStop::NAME then "stopping task"
      when ToolNames::TaskWait::NAME then "waiting for task"
      when ToolNames::WebFetch::NAME then "fetching URL"
      when ToolNames::AskUserQuestion::NAME then "asking user"
      when ToolNames::ListSessions::NAME then "listing sessions"
      when ToolNames::ListProjects::NAME then "listing projects"
      when ToolNames::ProjectMemory::NAME then "reading project memory"
      when ToolNames::SendNote::NAME then "sending a note"
      when ToolNames::AskSession::NAME then "asking a session"
      when ToolNames::Forward::NAME then "forwarding your message"
      when ToolNames::ContextRead::NAME then "reading attached context"
      when ToolNames::Delegate::NAME then "delegating"
      when ToolNames::DelegateResult::NAME then "waiting for a delegate"
      when ToolNames::ForgetOutputs::NAME then forget_outputs_action(call)
      when ToolNames::ObjectivesTool::NAME then objectives_proposal?(call) ? "proposing a change" : "recording a move"
      else registry_entry(registry, tool_name)&.label || "calling tool"
      end
    end

    # memory_write's label: a call with only a description changes the index line.
    def memory_write_action(call)
      return "saving memory" unless call.is_a?(Hash)
      return "removing memory" if call[:remove].to_s.strip.downcase == "true"
      return "updating memory description" if call[:content].to_s.empty? && !call[:description].to_s.strip.empty?

      "saving memory"
    end

    # forget_outputs' label: a call with only restore brings outputs back;
    # list reads the context and changes nothing.
    def forget_outputs_action(call)
      return "forgetting outputs" unless call.is_a?(Hash)

      request = Tools::ForgetOutputs.parse(call)
      return "listing context" if request.list
      return "restoring outputs" if !request.forget? && request.restore?

      "forgetting outputs"
    end

    # "error" for an "Error:" result, and for an execute whose command
    # exited non-zero (its last "exit: N" line; no number: killed by a
    # signal), so the turn tally's "(N failed)" counts it; but not a grep
    # that found nothing (no_match?, given the +command+): that stays "ok".
    # Also for a task_wait whose task failed (exited non-zero or without an
    # exit code): its header's status, never a line of the log's tail.
    # "stopped" for a
    # task_wait the user's Stop ended (the task itself runs on), for one
    # whose task was stopped (the stop-task button, or the model's task_stop),
    # and for a command the user's Stop (or a signal to chi, a session stop)
    # killed or kept from starting: a cancel, not a failure (its text still
    # starts "Error:" for the model).
    # A task_wait's own outcome is read from its header alone: the log's tail
    # can print any line, "status: stopped" included.
    def tool_activity_status(result, tool_name = nil, command: nil)
      text = result.to_s
      return "stopped" if [ToolNames::Execute::NOT_RUN_ON_STOP, *ToolNames::Execute::NOT_RUN.values].include?(text)
      if tool_name == ToolNames::Execute::NAME &&
         text.start_with?(ToolNames::Execute::STOPPED_BY_USER, *ToolNames::Execute::STOPPED_BY.values)
        return "stopped"
      end
      return "error" if text.start_with?("Error:")
      # Still running, as a task: its output tail may hold any "exit: N".
      return "ok" if handed_over?(tool_name, text)
      if tool_name == ToolNames::Execute::NAME && execute_failed?(text)
        return no_match?(text, command) ? "ok" : "error"
      end

      if tool_name == ToolNames::TaskWait::NAME
        # The header: every line before the log's tail (output_tail:), which can print any line.
        header = text.split(/^output_tail:$/, 2).first.to_s
        return "stopped" if header.match?(/^(wait_result: canceled|status: stopped)$/)
        return "error" if header[/^status: (\S+)$/, 1] == "failed"
      end

      "ok"
    end

    # An execute still running at its limit (or when a message from the user
    # waited), handed over as a task (ToolNames::Execute::HANDED_OVER).
    def handed_over?(tool_name, text)
      return false unless tool_name == ToolNames::Execute::NAME && text.to_s.start_with?(ToolNames::Execute::HANDED_OVER)

      # The first line only, scrubbed: a regexp raises on bytes that aren't UTF-8.
      text.to_s.each_line.first.to_s.scrub.match?(HANDED_OVER_START)
    end

    HANDED_OVER_START = /\A#{Regexp.escape(ToolNames::Execute::HANDED_OVER)} #{ToolNames::Execute::HANDED_OVER_AFTER}/

    def execute_failed?(text)
      code = execute_exit_code(text)
      !code.nil? && code != "0"
    end

    # The code on an execute result's last "exit: N" line ("" when killed
    # by a signal); nil with no exit line.
    def execute_exit_code(text)
      exit_line = text.to_s.lines.reverse_each.find { |line| line.start_with?("exit: ") }
      exit_line && exit_line[/\Aexit: (\d*)/, 1]
    end

    # The grep family: exit 1 means "searched, found nothing".
    NO_MATCH_COMMANDS = %w[grep egrep fgrep rg ag pgrep].freeze
    # Commands that can fail without a message, so an "&&" after them may
    # hide which step exited 1.
    SILENT_FAILERS = ["test", "[", "[[", "false", "diff", "cmp", "which", "type", "hash"].freeze
    QUIET_FLAGS = %w[-q --quiet -s].freeze
    # Any output sent to /dev/null (">", "1>", "2>", ">>"): its message may be gone.
    TO_DEV_NULL = %r{>\s*/dev/null}
    # Commands that end the script with their own code: the exit 1 may be theirs.
    EXITS = %w[exit return].freeze

    # An execute that exited 1 with no stderr block, whose last step is a
    # grep-family command, and where no "&&" follows a step that could have
    # failed silently: a search that found nothing, not a failure. Also
    # false with a background "&" step (CommandSteps splits "&>" there too),
    # an earlier exit/return, or set -e (any earlier step's failure ends the
    # script). When unsure (no command, a command CommandSteps can't read),
    # false.
    def no_match?(text, command)
      return false if command.nil? || execute_exit_code(text) != "1"
      return false if text.to_s.each_line.any? { |line| line.chomp == "stderr:" }

      steps = CommandSteps.parse(command)&.steps
      return false unless steps && NO_MATCH_COMMANDS.include?(step_words(steps.last).first)
      return false if steps.any? { |step| step.op == "&" }
      return false if steps[0...-1].any? { |step| ends_script?(step) }

      steps.each_cons(2).none? { |step, after| after.op == "&&" && silent_failer?(step) }
    end

    # A step's words from its command word on: no NAME=value prefixes, the
    # command word without its path.
    def step_words(step)
      words = Guardrails::ShellLex.lex(step.text).filter_map { |kind, value| value if kind == :word }
      words = words.drop_while { |word| word.match?(/\A[A-Za-z_][A-Za-z0-9_]*=/) }
      return [] if words.empty?

      [File.basename(words.first), *words.drop(1)]
    end

    # exit / return, or set -e (-e alone or in a flag group, -o errexit).
    def ends_script?(step)
      name, *args = step_words(step)
      return true if EXITS.include?(name)
      return false unless name == "set"

      args.any? { |arg| arg.match?(/\A-[a-z]*e/) } || args.each_cons(2).include?(%w[-o errexit])
    end

    def silent_failer?(step)
      return true if step.text.match?(TO_DEV_NULL) || step.text.lstrip.start_with?("((")

      name, *args = step_words(step)
      return true if SILENT_FAILERS.include?(name)
      return true if name == "command" && args.intersect?(%w[-v -V])
      return true if NO_MATCH_COMMANDS.include?(name) && args.intersect?(QUIET_FLAGS)

      name == "git" && args.first == "diff" && args.intersect?(%w[--quiet --exit-code])
    end

    # +surface+: the turn's Tools::ToolSurface, which a tool's entry is
    # looked up in, for a preview that reads it (call_tool's); nil outside a
    # turn (+registry+'s entry then).
    def tool_activity_params(tool_name, call, registry: nil, surface: nil)
      case tool_name
      when ToolNames::Execute::NAME
        "command=#{preview_tool_param(call[:content])}"
      when ToolNames::Read::NAME
        parts = ["path=#{preview_tool_param(call[:content])}"]
        range = format_line_range(call)
        parts << "lines=#{range}" if range
        parts.join(" ")
      when ToolNames::Write::NAME
        "path=#{preview_tool_param(call[:path])}"
      when ToolNames::Edit::NAME
        parts = ["path=#{preview_tool_param(call[:path])}"]
        range = format_line_range(call)
        parts << "lines=#{range}" if range
        parts.join(" ")
      when ToolNames::MemoryRead::NAME
        parts = []
        name = call[:content].to_s.strip
        parts << "name=#{preview_tool_param(name)}" unless name.empty?
        scope = call[:scope].to_s.strip
        parts << "scope=#{preview_tool_param(scope)}" unless scope.empty?
        parts.join(" ")
      when ToolNames::MemoryWrite::NAME
        parts = []
        path = call[:path].to_s.strip
        parts << "name=#{preview_tool_param(path)}" unless path.empty?
        scope = call[:scope].to_s.strip
        parts << "scope=#{preview_tool_param(scope)}" unless scope.empty?
        desc = call[:description].to_s.strip
        parts << "description=#{preview_tool_param(desc)}" unless desc.empty?
        parts << "remove=true" if call[:remove].to_s.strip.downcase == "true"
        parts.join(" ")
      when ToolNames::TaskCreate::NAME
        parts = ["command=#{preview_tool_param(call[:content])}"]
        cwd = call[:cwd].to_s.strip
        parts << "cwd=#{preview_tool_param(cwd)}" unless cwd.empty?
        env = call[:env].to_s.strip
        parts << "env=#{preview_tool_param(env)}" unless env.empty?
        parts.join(" ")
      when ToolNames::TaskGet::NAME, ToolNames::TaskStop::NAME
        "id=#{preview_tool_param(call[:content])}"
      when ToolNames::TaskWait::NAME
        parts = ["id=#{preview_tool_param(call[:content])}"]
        timeout = call[:timeout].to_s.strip
        tail_lines = call[:tail_lines].to_s.strip
        done_pattern = call[:done_pattern].to_s.strip
        parts << "timeout=#{preview_tool_param(timeout)}" unless timeout.empty?
        parts << "tail_lines=#{preview_tool_param(tail_lines)}" unless tail_lines.empty?
        parts << "done_pattern=#{preview_tool_param(done_pattern)}" unless done_pattern.empty?
        parts.join(" ")
      when ToolNames::TaskList::NAME
        nil
      when ToolNames::WebFetch::NAME
        "url=#{preview_tool_param(call[:content])}"
      when ToolNames::ListSessions::NAME
        call[:cwd].to_s.strip.empty? ? nil : "cwd=#{preview_tool_param(call[:cwd])}"
      when ToolNames::ListProjects::NAME
        nil
      when ToolNames::ProjectMemory::NAME
        parts = ["project=#{preview_tool_param(call[:project])}"]
        name = call[:content].to_s.strip
        parts << "name=#{preview_tool_param(name)}" unless name.empty?
        parts.join(" ")
      when ToolNames::SendNote::NAME
        "session=#{preview_tool_param(call[:session])} text=#{preview_tool_param(call[:content])}"
      when ToolNames::AskSession::NAME
        next_token = call[:token].to_s.strip
        next_token.empty? ? "session=#{preview_tool_param(call[:session])} question=#{preview_tool_param(call[:content])}" : "token"
      when ToolNames::Forward::NAME
        parts = %i[session project message].filter_map do |key|
          "#{key}=#{preview_tool_param(call[key])}" unless call[key].to_s.strip.empty?
        end
        parts.join(" ")
      when ToolNames::ContextRead::NAME
        parts = []
        parts << "name=#{preview_tool_param(call[:content])}" unless call[:content].to_s.strip.empty?
        parts << "offset=#{preview_tool_param(call[:offset])}" unless call[:offset].to_s.strip.empty?
        parts << "limit=#{preview_tool_param(call[:limit])}" unless call[:limit].to_s.strip.empty?
        parts.empty? ? nil : parts.join(" ")
      when ToolNames::Delegate::NAME
        parts = []
        parts << "session=#{preview_tool_param(call[:session])}" unless call[:session].to_s.strip.empty?
        parts << "model=#{preview_tool_param(call[:model])}" unless call[:model].to_s.strip.empty?
        parts << "toolkit=#{preview_tool_param(call[:toolkit])}" unless call[:toolkit].to_s.strip.empty?
        parts << "bundles=#{preview_tool_param(call[:bundles])}" unless call[:bundles].to_s.strip.empty?
        parts << "task=#{preview_tool_param(call[:content])}"
        parts << "wait=#{preview_tool_param(call[:wait])}" unless call[:wait].nil? || call[:wait].to_s.strip.empty?
        parts.join(" ")
      when ToolNames::DelegateResult::NAME
        call[:session].to_s.strip.empty? ? nil : "session=#{preview_tool_param(call[:session])}"
      when ToolNames::ForgetOutputs::NAME
        request = Tools::ForgetOutputs.parse(call)
        parts = []
        ids = request.ids + request.entries
        parts << "list=#{preview_tool_param(request.list.to_s)}" if request.list
        parts << "ids=#{preview_tool_param(ids.join(","))}" unless ids.empty?
        parts << "steps=#{preview_tool_param(request.steps.join(","))}" unless request.steps.empty?
        parts << "keep=#{preview_tool_param(request.keep.keys.join(","))}" unless request.keep.empty?
        parts << "restore=#{preview_tool_param(request.restore.join(","))}" if request.restore?
        parts << "note=#{preview_tool_param(request.note)}" unless request.note.empty?
        parts << "dry_run" if request.dry_run
        parts.empty? ? nil : parts.join(" ")
      when ToolNames::ObjectivesTool::NAME
        parts = ["id=#{preview_tool_param(call[:id])}", *objectives_state_param(call), "note=#{preview_tool_param(call[:note])}"]
        parts.unshift("change=#{preview_tool_param(call[:change])}") if objectives_proposal?(call)
        parts << "evidence=#{preview_tool_param(call[:evidence])}" unless call[:evidence].to_s.strip.empty?
        parts.join(" ")
      when ToolNames::AskUserQuestion::NAME
        parts = ["question=#{preview_tool_param(call[:question] || call[:content])}"]
        opts = call[:options]
        parts << "options=#{preview_tool_param(Array(opts).join(","))}" if opts && !Array(opts).empty?
        parts.join(" ")
      else
        registry_params(surface ? surface.registered[tool_name.to_s] : registry_entry(registry, tool_name), call,
                        surface)
      end
    end

    def registry_entry(registry, tool_name) = registry && !tool_name.nil? ? registry[tool_name] : nil

    # A plugin tool's label ("chrome: screenshot"), what the UIs show for
    # its raw name; nil for a built-in, an unknown tool or an empty label.
    def plugin_label(tool_name, registry:)
      entry = registry_entry(registry, tool_name)
      label = entry && !entry.core? ? entry.label.to_s.strip : ""
      label.empty? ? nil : label
    end

    # A registry tool's params: its preview, else each given argument as
    # key="value" (the parsers' args:, which a registry-less reader such as
    # the web's reload also has); nil for a tool the registry doesn't know
    # that has no args:, and for a built-in without its own words above
    # (the reminder tools). A missing surface (Tools::MissingSurface) is
    # raised, never taken as a failing preview.
    def registry_params(entry, call, surface = nil)
      return nil if entry&.core?
      return nil if entry.nil? && !call[:args].is_a?(Hash)

      if entry&.preview
        begin
          return entry.preview_of(call, surface)
        rescue Tools::MissingSurface
          raise
        rescue StandardError => e
          Log.warn(:plugins, "plugin_preview_failed", tool: entry.name, error: e.class.name,
                                                      msg: "#{entry.name} preview failed: #{e.message}")
        end
      end

      given = call[:args].is_a?(Hash) ? call[:args] : call.except(:name)
      parts = given.filter_map do |key, value|
        next if value.nil? || value.to_s.strip.empty?

        "#{key}=#{preview_tool_param(value.is_a?(Hash) || value.is_a?(Array) ? JSON.generate(value) : value)}"
      end
      parts.empty? ? nil : parts.join(" ")
    end

    def format_line_range(call)
      start_line = call[:start_line].to_s.strip
      end_line = call[:end_line].to_s.strip
      return nil if start_line.empty? && end_line.empty?

      "#{start_line.empty? ? "?" : start_line}-#{end_line.empty? ? "?" : end_line}"
    end

    def preview_tool_param(value)
      text = value.to_s.gsub(/\s+/, " ").strip
      return '""' if text.empty?

      if text.length > TOOL_ACTIVITY_PREVIEW_LIMIT
        text = "#{text[0, TOOL_ACTIVITY_PREVIEW_LIMIT - 1]}…"
      end
      text.inspect
    end
  end
end
