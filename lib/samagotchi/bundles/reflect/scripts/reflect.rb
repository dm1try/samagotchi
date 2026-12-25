# frozen_string_literal: true

# The Reflect page (#/p/reflect, chi page run reflect), from the reflect
# bundle (docs/bundles.md, "The reflect bundle"): how one project's sessions
# went over the last 14 days and the last 24 hours, and the worst turns'
# failing calls. Read-only, no model: counts from runtime.sessions, the
# failing calls from runtime.turn_excerpts. To make it your own, copy this
# file to ~/.config/samagotchi/pages/reflect.rb (chi page list --format json
# gives its path as script) and change it: yours replaces this one.
#
# Which project: the folder `chi page run` was typed in (runtime.launch_dir),
# else the newest session you started (chi web's Refresh has no folder).
# config.yml `bundles: reflect:` takes include_text (each worst turn's
# prompt and answer) and mask_names (MCP names and the project masked, no
# failing calls: keeps your other sessions' failing-call text off the page).
#
# The text reads as plain text too (chi web's Markdown is off by default): no
# headings or bold, only `code`. A table has no title of its own, so each
# table's first column is named for the table: `chi page run reflect
# --format lines` shows a reader only the labels.

require "time"

DAY = 86_400
# Rows a table shows; the rest are counted in its total (Tools, Approvals).
TOOL_ROWS = 15
RULE_ROWS = 15
PLUGIN_ROWS = 10
MODEL_ROWS = 10
WORST_SESSIONS = 10
# The worst turns whose failing calls the page asks for.
WORST_TURNS = 12
# How long a name a cell keeps (an MCP tool, a rule, a bundle, a model).
NAME_CHARS = 60
# The page's budget as `--format lines` prints it (40,000 characters and 60
# KB, what one execute output keeps whole), with a margin for the lines this
# estimate doesn't count. Past it, the page asks for half the turns, twice
# at most.
BUDGET_CHARS = 36_000
BUDGET_BYTES = 54 * 1024
HALVINGS = 2
CELL_CHARS = 300

# The helpers below are the script's own (the runner's wrap module keeps
# them off Object), so the classes after them don't see them.
def cut(text, chars) = text.size > chars ? "#{text[0, chars - 1]}…" : text

def plural(count, word) = "#{count} #{word}#{"s" unless count == 1}"

def time_of(iso)
  iso.is_a?(String) ? Time.iso8601(iso) : nil
rescue ArgumentError
  nil
end

# A time as the page shows it, in this machine's zone; nil for none.
def clock(iso)
  at = iso.is_a?(Time) ? iso : time_of(iso)
  at&.localtime&.strftime("%Y-%m-%d %H:%M")
end

def day(iso) = time_of(iso)&.localtime&.strftime("%Y-%m-%d")

def pct(part, whole) = whole.zero? ? nil : (100.0 * part / whole).round(1)

def median(values)
  return nil if values.empty?

  sorted = values.sort
  mid = sorted.size / 2
  sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
end

def sum_hashes(hashes)
  hashes.each_with_object(Hash.new(0)) { |hash, sums| hash.each { |key, n| sums[key] += n } }
end

# Owner-written MCP names (an mcp__ tool, a <server>/<tool> name) as mcp:1,
# mcp:2, … in the order they first show on the page, when masked; every
# other name cut. call_tool is chi's own tool and stays.
class Names
  def initialize(mask)
    @mask = mask
    @masks = {}
  end

  def mask? = @mask

  def self.mcp?(name) = name.start_with?("mcp__") || name.include?("/")

  def show(name)
    name = name.to_s
    return name.size > NAME_CHARS ? "#{name[0, NAME_CHARS - 1]}…" : name unless @mask && Names.mcp?(name)

    @masks[name] ||= "mcp:#{@masks.size + 1}"
  end
end

# The page's blocks, kept as data until the end: the budget is checked on
# them before ui draws them.
class Blocks
  attr_reader :list

  def initialize = @list = []

  def text(text) = @list << [:text, text]

  def table(rows, columns:, **options)
    # As the table stores them (at most CELL_CHARS), so the size is right.
    rows = rows.map { |row| row.transform_values { |v| v.is_a?(String) && v.size > CELL_CHARS ? "#{v[0, CELL_CHARS - 1]}…" : v } }
    @list << [:table, rows, { columns: columns, **options }]
  end

  # About what `--format lines` prints of them: [characters, bytes].
  def size
    lines = @list.flat_map do |kind, data, options|
      next data.split("\n", -1) if kind == :text

      formats = options.fetch(:format, {})
      cells = ->(row) { options[:columns].keys.map { |key| cell(row[key], formats[key]) }.join(" | ") }
      [options[:columns].values.join(" | "), *data.map(&cells), *(cells.call(options[:total]) if options[:total])]
    end
    lines += @list.map { "== block 00: table" }
    [lines.sum { |line| line.size + 1 }, lines.sum { |line| line.bytesize + 1 }]
  end

  def over? = size.then { |chars, bytes| chars > BUDGET_CHARS || bytes > BUDGET_BYTES }

  def draw(ui)
    @list.each { |kind, data, options| kind == :text ? ui.text(data) : ui.table(data, **options) }
  end

  private

  def cell(value, column_format)
    return value.to_s[0, 8] if column_format == :session # a full id, printed as its first 8

    case value
    when nil then "—"
    when Float then format("$%.4f", value)
    else value.to_s
    end
  end
end

# One turn with its session.
Turn = Struct.new(:session, :counts, :at) do
  def failed? = counts.status == "failed"
  def you? = counts.cancel == "you"
end

# The model a session's last turn ran on, else the one chosen for it (which
# may be "main:served").
def ran_on(session)
  session.turns.filter_map { |t| t.model }.last || session.model_name
end

def turn_row(label, turns, lines: nil, recent: false)
  row = { "what" => label, "turns" => turns.size, "failed" => turns.count(&:failed?),
          "failed_pct" => pct(turns.count(&:failed?), turns.size), "you" => turns.count(&:you?),
          "hook" => turns.count { |t| t.counts.cancel == "hook" },
          "interrupted" => turns.count { |t| t.counts.cancel == "interrupted" }, "lines" => lines }
  return row unless recent

  row.merge("tool_errors" => turns.sum { |t| t.counts.tool_errors.to_i }, "cost" => turns.sum { |t| t.counts.cost.to_f })
end

TURN_COLUMNS = { "failed" => "Failed", "failed_pct" => "Failed %", "you" => "Canceled by you", "hook" => "Canceled by a hook",
                 "interrupted" => "Interrupted" }.freeze

def turn_table(blocks, label, turns, lines:, recent: false)
  # A phone shows no column labels: the 24-hour rows say their window.
  window = recent ? ", 24 hours" : ""
  rows = [turn_row("person turns#{window}", turns.reject { |t| t.counts.automatic }, recent: recent),
          turn_row("automatic turns#{window}", turns.select { |t| t.counts.automatic }, recent: recent),
          turn_row("all#{window}", turns, lines: lines, recent: recent)]
  columns = { "what" => label, "turns" => "Turns", **TURN_COLUMNS, "lines" => "Mid-turn lines from you" }
  columns.merge!("tool_errors" => "Tool errors", "cost" => "Cost") if recent
  blocks.table rows, columns: columns, key: %w[turns failed], format: recent ? { "cost" => :money } : {}
end

# The worst turns, at most WORST_TURNS, no repeats: every failed turn of the
# last day; the most tool errors (the last day first); canceled by you; the
# other failed turns.
def worst_turns(turns, recent_since)
  recent = ->(t) { t.at && t.at >= recent_since }
  newest = ->(list) { list.sort_by { |t| -(t.at || Time.at(0)).to_f } }
  errors = turns.select { |t| t.counts.tool_errors.to_i.positive? }
  by_errors = ->(list) { list.sort_by { |t| [-t.counts.tool_errors.to_i, -(t.at || Time.at(0)).to_f] } }
  picked = newest.call(turns.select { |t| t.failed? && recent.call(t) }) +
           by_errors.call(errors.select(&recent)) + by_errors.call(errors.reject(&recent)) +
           newest.call(turns.select(&:you?)) + newest.call(turns.select(&:failed?))
  picked.uniq { |t| [t.session.id, t.counts.id] }.first(WORST_TURNS)
end

def failing_rows(result, names)
  result.excerpts.flat_map do |excerpt|
    base = { "session" => excerpt.session_id, "turn" => excerpt.turn_id.to_s[0, 8], "when" => clock(excerpt.started_at) }
    calls = excerpt.calls.map do |call|
      tool = call.target ? "#{names.show(call.tool)} → #{call.target}" : names.show(call.tool)
      base.merge("tool" => tool, "status" => excerpt.paired ? call.status : "#{call.status} (unpaired)",
                 "args" => call.args, "result" => call.result)
    end
    calls + (excerpt.failure ? [base.merge("tool" => "turn failed", "status" => excerpt.status, "result" => excerpt.failure)] : [])
  end
end

settings = runtime.settings
include_text = settings["include_text"] == true
names = Names.new(settings["mask_names"] == true)
list = runtime.sessions(project: runtime.launch_dir)
now = Time.now
since = time_of(list.since) || (now - (14 * DAY))
recent_since = now - DAY

# The reflect chain's own sessions (its links and its anchor, the first
# manual run) aren't counted: a reflect schedule is one titled "reflect…".
schedules_note = nil
reflect = begin
  runtime.schedules.select { |schedule| schedule.title.to_s.downcase.start_with?("reflect") }
rescue StandardError => e
  schedules_note = "Reflect sessions aren't left out: #{cut(e.message.to_s, 200)}"
  []
end
reflect_ids = reflect.map(&:id)
anchors = reflect.map(&:anchor)
sessions = list.sessions.reject { |s| reflect_ids.include?(s.schedule_id) || anchors.include?(s.id) }
left_out = list.sessions.size - sessions.size

project = list.project
project_words = if project.nil? then nil
                elsif names.mask? then "this project"
                else "#{project.name} (#{project.path})"
                end
title = if project.nil?
          "Reflect"
        else
          "Reflect: #{names.mask? ? "this project" : project.name}"
        end
picked = { "folder" => "the folder chi page run was typed in", "newest" => "the newest session you started" }[list.picked_by]

page title do |ui|
  if project.nil? || sessions.empty?
    head = project ? "Project #{project_words}, picked by #{picked}.\n\n" : ""
    note = left_out.positive? ? " (#{plural(left_out, "reflect session")} left out)" : ""
    ui.text "#{head}No sessions in the last 14 days#{note}."
    next
  end

  blocks = Blocks.new
  turns = sessions.flat_map { |s| s.turns.map { |t| Turn.new(s, t, time_of(t.started_at)) } }
  recent = turns.select { |t| t.at && t.at >= recent_since }

  # 1. The header.
  delegates = sessions.count(&:delegate)
  links = sessions.count(&:chain_link)
  header = ["Project #{project_words}, picked by #{picked}.",
            "Last 14 days since #{day(list.since)}; last 24 hours since #{clock(recent_since)}.",
            "#{plural(sessions.size, "session")} (#{plural(delegates, "delegate")}, #{plural(links, "chain link")})" \
            "#{"; #{plural(left_out, "reflect session")} left out" if left_out.positive?}" \
            "#{"; at most #{sessions.size + left_out} sessions read" if list.sessions_capped}."]
  others = list.projects
  unless others.empty?
    header << if names.mask?
                "#{plural(others.size, "other project")} in the window."
              else
                "Other projects: #{others.first(10).map { |p| "#{cut(p.name, NAME_CHARS)} (#{p.session_count})" }.join(", ")}" \
                  "#{", and #{others.size - 10} more" if others.size > 10}."
              end
  end
  header << "#{plural(list.unreadable, "file")} didn't read." if list.unreadable.positive?
  header << schedules_note if schedules_note
  blocks.text header.join("\n")

  # 2-3. Turns, over 14 days and the last 24 hours.
  turn_table(blocks, "Turns (14 days)", turns, lines: sessions.sum(&:mid_turn_lines))
  turn_table(blocks, "Last 24 hours", recent, lines: nil, recent: true)

  # 4. Failures by kind; clean since: the turns of its last session after it that didn't fail.
  failed = turns.select(&:failed?)
  unless failed.empty?
    rows = failed.group_by { |t| t.counts.failure_kind.to_s }.map do |kind, list_of|
      last = list_of.max_by { |t| t.at.to_f }
      after = turns.select { |t| t.session.equal?(last.session) && t.at && last.at && t.at > last.at && !t.failed? }
      { "kind" => kind, "failed" => list_of.size, "recent" => list_of.count { |t| recent.include?(t) },
        "last" => clock(last.at), "models" => list_of.map { |t| t.counts.model.to_s }.uniq.sort.join(", "),
        "clean" => after.size, "_at" => last.at.to_f }
    end
    rows = rows.sort_by { |row| [-row["_at"], row["kind"]] }.map { |row| row.except("_at") }
    blocks.table rows, columns: { "kind" => "Failure", "failed" => "Failed (14 days)", "recent" => "Failed (24 hours)",
                                  "last" => "Last seen", "models" => "Models", "clean" => "Clean since" },
                       key: %w[failed last]
  end

  # 5. Tools with an error; clean since: that tool's calls after its last error, project-wide.
  calls = sum_hashes(sessions.map(&:tool_calls_by_tool))
  errors = sum_hashes(sessions.map(&:tool_errors_by_tool))
  unless errors.empty?
    rows = errors.sort_by { |tool, n| [-n, tool] }.first(TOOL_ROWS).map do |tool, n|
      erred = turns.select { |t| t.counts.tool_errors_by_tool[tool].to_i.positive? }
      last = erred.max_by { |t| t.at.to_f }&.at
      clean = last ? turns.select { |t| t.at && t.at > last }.sum { |t| t.counts.tool_calls_by_tool[tool].to_i } : nil
      { "tool" => names.show(tool), "calls" => calls[tool], "errors" => n, "pct" => pct(n, calls[tool]),
        "recent" => recent.sum { |t| t.counts.tool_errors_by_tool[tool].to_i }, "last" => clock(last), "clean" => clean }
    end
    all_calls = calls.values.sum
    all_errors = errors.values.sum
    blocks.table rows, columns: { "tool" => "Tool", "calls" => "Calls", "errors" => "Errors", "pct" => "Error %",
                                  "recent" => "Errors (24 hours)", "last" => "Last seen", "clean" => "Clean since" },
                       format: { "calls" => :count, "errors" => :count }, key: %w[errors last],
                       total: { "tool" => "all tools (#{errors.size} with errors)", "calls" => all_calls,
                                "errors" => all_errors, "pct" => pct(all_errors, all_calls),
                                "recent" => recent.sum { |t| t.counts.tool_errors.to_i } }
  end

  # 6. Approvals by rule, blocked and auto-allowed.
  rules = sessions.each_with_object({}) do |s, sums|
    s.approvals_by_rule.each do |rule, counts|
      row = sums[rule] ||= Hash.new(0)
      counts.each { |key, n| row[key] += n }
    end
  end
  guard = "#{plural(sessions.sum(&:blocked), "call")} blocked (every guardrail deny: a rule, a hook, you, a parent, the " \
          "toolkit), #{sessions.sum(&:auto_allowed)} allowed by System 1."
  cap = sessions.any?(&:cards_at_cap) ? "At least: a session's cards keep only the last 20 questions and cards.\n" : ""
  if rules.empty?
    blocks.text "#{cap}No approvals asked. #{guard}"
  else
    approval_columns = { "asked" => "Asked", "once" => "Once", "wide" => "Wide", "denied" => "Denied",
                         "unanswered" => "Unanswered", "by_parent" => "By a parent" }
    rows = rules.sort_by { |rule, counts| [-counts["asked"], rule] }.first(RULE_ROWS).map do |rule, counts|
      { "rule" => cut(rule, NAME_CHARS), **approval_columns.keys.to_h { |key| [key, counts[key]] } }
    end
    total = approval_columns.keys.to_h { |key| [key, rules.values.sum { |counts| counts[key] }] }
    blocks.table rows, columns: { "rule" => "Approval rule", **approval_columns }, key: %w[asked denied],
                       total: { "rule" => "all rules (#{rules.size})", **total }
    blocks.text "#{cap}#{guard}"
  end

  # 7. Plugins: hook notices, steers and the turns a hook cancelled, by bundle.
  notices = sum_hashes(sessions.map(&:hook_notices_by_bundle))
  steers = sum_hashes(sessions.map(&:steers_by_source))
  cancels = turns.filter_map { |t| t.counts.cancel_bundle if t.counts.cancel == "hook" }.tally
  bundles = (notices.keys + steers.keys + cancels.keys).uniq
  unless bundles.empty?
    rows = bundles.map { |b| { "bundle" => names.show(b), "notices" => notices[b], "steers" => steers[b], "cancels" => cancels[b] || 0 } }
                  .sort_by { |row| [-(row["notices"] + row["steers"] + row["cancels"]), row["bundle"]] }
    blocks.table rows.first(PLUGIN_ROWS), columns: { "bundle" => "Plugin", "notices" => "Hook notices", "steers" => "Steers",
                                                     "cancels" => "Turns it cancelled" },
                                          key: %w[notices steers]
    blocks.text "At least: a session's cards keep only the last 20 notices." if sessions.any?(&:notices_at_cap)
  end

  # 8. By day (turn cost only).
  rows = turns.group_by { |t| day(t.counts.started_at) }.sort_by { |d, _| d.to_s }.reverse.map do |d, of_day|
    { "day" => d, "turns" => of_day.size, "failed" => of_day.count(&:failed?), "you" => of_day.count(&:you?),
      "errors" => of_day.sum { |t| t.counts.tool_errors.to_i }, "cost" => of_day.sum { |t| t.counts.cost.to_f } }
  end
  blocks.table rows, columns: { "day" => "Day", "turns" => "Turns", "failed" => "Failed", "you" => "Canceled by you",
                                "errors" => "Tool errors", "cost" => "Cost" },
                     format: { "cost" => :money }, key: %w[turns failed]

  # 9. By model.
  by_model = turns.group_by { |t| t.counts.model.to_s.empty? ? "(none)" : t.counts.model }
  rows = by_model.sort_by { |model, of_model| [-of_model.size, model] }.first(MODEL_ROWS).map do |model, of_model|
    used = of_model.filter_map { |t| t.counts.context_used_tokens }
    windows = of_model.map(&:session).uniq.filter_map(&:context_window)
    { "model" => names.show(model), "turns" => of_model.size, "failed_pct" => pct(of_model.count(&:failed?), of_model.size),
      "error_pct" => pct(of_model.sum { |t| t.counts.tool_errors.to_i }, of_model.sum { |t| t.counts.tool_calls.to_i }),
      "cost" => of_model.sum { |t| t.counts.cost.to_f }, "median" => median(used)&.round, "max" => used.max, "window" => windows.max }
  end
  blocks.table rows, columns: { "model" => "Model", "turns" => "Turns", "failed_pct" => "Failed %", "error_pct" => "Tool error %",
                                "cost" => "Cost", "median" => "Context, median", "max" => "Context, max",
                                "window" => "Context window" },
                     format: { "cost" => :money, "median" => :count, "max" => :count, "window" => :count },
                     key: %w[turns failed_pct]

  # 10. Worst sessions: failed turns, then canceled by you, tool errors, cost.
  worst = sessions.reject { |s| s.turns.empty? }.map do |s|
    [s, s.turns.count { |t| t.status == "failed" }, s.turns.count { |t| t.cancel == "you" },
     s.turns.sum { |t| t.tool_errors.to_i }, s.turns.sum { |t| t.cost.to_f }]
  end
  worst = worst.sort_by { |s, f, y, e, c| [-f, -y, -e, -c, s.id] }.first(WORST_SESSIONS)
  rows = worst.map do |s, f, y, e, c|
    { "session" => s.id, "failed" => f, "you" => y, "errors" => e, "cost" => c, "turns" => s.turns.size,
      "model" => names.show(ran_on(s)), "updated" => clock(s.updated_at),
      "context" => s.turns.filter_map(&:context_used_tokens).max }
  end
  blocks.table rows, columns: { "session" => "Worst session", "failed" => "Failed", "you" => "Canceled by you",
                                "errors" => "Tool errors", "cost" => "Cost", "turns" => "Turns", "model" => "Model",
                                "updated" => "Updated", "context" => "Context, max" },
                     format: { "session" => :session, "cost" => :money, "context" => :count }, key: %w[failed errors]

  # 11-12. The worst turns' failing calls (and, with include_text, their text).
  # Kept apart until the budget check: they are the part that can grow.
  tail = lambda do |pairs, asked|
    part = Blocks.new
    if names.mask?
      part.text "Failing calls are left out (reflect.mask_names): it keeps your other sessions' failing-call text off the page."
      next part
    end
    next part if pairs.empty?

    result = runtime.turn_excerpts(pairs, include_text: include_text)
    rows = failing_rows(result, names)
    unless rows.empty?
      part.table rows, columns: { "session" => "Failing call: session", "turn" => "Turn", "when" => "When", "tool" => "Tool",
                                  "status" => "Status", "args" => "Args", "result" => "Result" },
                       key: %w[tool status], format: { "session" => :session }
    end
    notes = []
    notes << "#{plural(result.left_out, "call")} left out (the ~4k-token cap)." if result.left_out.positive?
    notes << "#{plural(result.unpaired, "turn")} unpaired: their calls by tool, with no args or result." if result.unpaired.positive?
    notes << "#{plural(result.unreadable, "file")} didn't read." if result.unreadable.positive?
    notes << "The worst #{pairs.size} of #{asked} turns, to keep the page in its budget." if pairs.size < asked
    notes = ["No failing calls in the worst #{plural(pairs.size, "turn")}."] if rows.empty? && notes.empty?
    part.text notes.join("\n") unless notes.empty?
    if include_text && !result.excerpts.empty?
      part.table result.excerpts.map { |x|
                   { "session" => x.session_id, "turn" => x.turn_id.to_s[0, 8], "prompt" => x.prompt, "answer" => x.answer }
                 },
                 columns: { "session" => "Turn text: session", "turn" => "Turn", "prompt" => "Prompt", "answer" => "Answer" },
                 key: %w[turn prompt], format: { "session" => :session }
    end
    part
  end

  # 13. The cost line.
  turn_cost = turns.sum { |t| t.counts.cost.to_f }
  side = sessions.sum { |s| s.side_cost.to_f }
  older = sessions.any? { |s| (at = time_of(s.created_at)) && at < since }
  cost = "Cost: turns #{format("$%.4f", turn_cost)} (exact for the window), side requests #{format("$%.4f", side)}, " \
         "total #{format("$%.4f", turn_cost + side)}.#{" Side cost is a session total and includes requests before the window." if older}"

  pairs = worst_turns(turns, recent_since).map { |t| [t.session.id, t.counts.id] }
  asked = pairs.size
  part = tail.call(pairs, asked)
  HALVINGS.times do
    break unless pairs.size > 1 && Blocks.new.tap { |all| all.list.concat(blocks.list, part.list) }.over?

    pairs = pairs.first((pairs.size + 1) / 2)
    part = tail.call(pairs, asked)
  end
  blocks.list.concat(part.list)
  blocks.text cost
  blocks.draw(ui)
end
