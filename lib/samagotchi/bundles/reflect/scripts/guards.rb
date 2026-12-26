# frozen_string_literal: true

# The Guards page (#/p/guards, chi page run guards), from the reflect bundle
# (docs/bundles.md, "The Guards page"): what each guard blocked over the last
# days, what the model did next, and which blocks look wrong. Read-only, no
# model: runtime.guard_blocks gives each block with facts about it, and the
# rules below say which facts look wrong. A rule gives a hint to read the case,
# never a verdict.
#
# It shows counts. Text from your sessions comes only with show=cases, and
# never with mask_names.

require "time"

MAX_CASES = 20
# Under this many blocks a guard's numbers say little.
FEW = 10

def plural(count, word) = "#{count} #{word}#{"s" unless count == 1}"

def day(block) = block&.at && Time.iso8601(block.at).localtime.strftime("%Y-%m-%d")

# What one guard's blocks say. A rule is any object with these four, and the
# page below asks nothing else of a guard; one with no rule gets plain counts.
#   guard          the guard's name, as the reader gives it
#   judges?        whether it can say that a block looks wrong
#   call(block)    why the block looks wrong, in two or three words, else nil
#   lines(blocks)  the lines under the table
#
# This one goes by signs, facts of a block that look wrong: the first that
# holds counts.
Sign = Struct.new(:why, :line, :holds)
SignRule = Struct.new(:guard, :signs) do
  def judges? = true
  def call(block) = signs.find { |sign| sign.holds.call(block) }&.why

  def lines(blocks)
    counts = blocks.map { |block| call(block) }.tally
    signs.map { |sign| "- #{guard}, #{counts.fetch(sign.why, 0)}: #{sign.line}." }
  end
end

# No sign: how long the task ran that the model started in place of the call.
TaskTimeRule = Struct.new(:guard) do
  def judges? = false
  def call(_block) = nil

  def lines(blocks)
    known = blocks.filter_map(&:task_seconds)
    took = known.empty? ? "How long the tasks took instead isn't known" : "The task started instead took #{known.minmax.uniq.join(" to ")} seconds"
    ["- #{guard}: no sign. #{took} (known for #{known.size} of #{blocks.size})."]
  end
end

RULES = [
  SignRule.new("known-names", [
    Sign.new("word seen before", "the blocked word was already in an earlier result, as a whole word", ->(b) { b.word_seen }),
    Sign.new("same letters", "the blocked word is the known name but for case, dots or dashes", ->(b) { b.same_letters })
  ]),
  SignRule.new("loop-guard", [
    Sign.new("not a repeat", "the turn had fewer than 2 earlier results of the same call", ->(b) { b.repeats < 2 }),
    Sign.new("file changed", "a file was written after the last same call, so the result could be new", ->(b) { b.written_between })
  ]),
  TaskTimeRule.new("slow-commands")
].to_h { |rule| [rule.guard, rule] }.freeze

def why(block) = RULES[block.guard]&.call(block)

def guard_row(name, blocks)
  wrong = blocks.select { |block| why(block) }
  steps = blocks.map(&:next_step).tally
  { "guard" => name, "blocks" => blocks.size, "sessions" => blocks.map(&:session_id).uniq.size,
    "same" => steps.fetch("same", 0), "changed" => steps.fetch("changed", 0), "other" => steps.fetch("other", 0),
    "ended" => steps.fetch("ended", 0),
    "wrong" => RULES[blocks.first.guard]&.judges? ? "#{wrong.size} of #{blocks.size}" : "no sign for it",
    "last" => day(blocks.last), "last_wrong" => day(wrong.last), "note" => ("few: read the cases" if blocks.size < FEW) }
end

def case_row(block, name)
  { "day" => day(block), "session" => block.session_id, "guard" => name, "tool" => block.tool, "why" => why(block),
    "reason" => block.reason || "(not shown)", "call" => block.call,
    "next" => block.next_step == "ended" ? "(the turn ended)" : block.next_call }
end

days = param "days", { "14" => "14 days", "30" => "30 days", "90" => "90 days" }, label: "Period"
show = param "show", { "counts" => "counts", "cases" => "cases" }, label: "Show"
masked = runtime.settings["mask_names"] == true
cases = show == "cases" && !masked
found = runtime.guard_blocks(project: :all, days: days.to_i, include_text: cases)

guards = found.blocks.group_by(&:guard).sort_by { |name, blocks| [-blocks.size, name] }
# With mask_names a guard without a rule here shows as a number: its name may be your own.
others = guards.map(&:first) - RULES.keys
names = guards.to_h { |name, _| [name, masked && others.include?(name) ? "guard #{others.index(name) + 1}" : name] }
wrong, rest = found.blocks.reverse.partition { |block| why(block) }

page "Guards" do |ui|
  since = Time.iso8601(found.since).localtime.strftime("%Y-%m-%d")
  header = ["Tool calls your guards blocked: all projects, the last #{plural(found.days, "day")}, since #{since}."]
  header << if found.blocks.empty?
              "No blocks."
            else
              "#{plural(found.blocks.size, "block")} in #{plural(found.blocks.map(&:session_id).uniq.size, "session")}. " \
                "#{wrong.size} #{wrong.size == 1 ? "looks" : "look"} wrong. That is a hint to read the case, not a verdict."
            end
  undated = found.blocks.count { |block| block.at.nil? }
  header << "#{plural(undated, "block")} with no saved time: counted here, but may be older." if undated.positive?
  header << "#{plural(found.unpaired, "more block")} left out: the call couldn't be found." if found.unpaired.positive?
  header << "More sessions matched than were read." if found.sessions_capped
  header << "#{plural(found.unreadable, "file")} didn't read." if found.unreadable.positive?
  ui.text header.join("\n")

  unless guards.empty?
    ui.table guards.map { |name, blocks| guard_row(names[name], blocks) },
             columns: { "guard" => "Guard", "blocks" => "Blocks", "wrong" => "Look wrong", "sessions" => "Sessions",
                        "same" => "Next: same call", "changed" => "Next: same tool, changed", "other" => "Next: another tool",
                        "ended" => "Next: turn ended", "last" => "Last block", "last_wrong" => "Last that looks wrong",
                        "note" => "Note" },
             key: %w[blocks wrong]
    lines = guards.flat_map { |name, blocks| RULES[name]&.lines(blocks) || [] }
    ui.text ["What looks wrong:", *lines].join("\n") unless lines.empty?
  end

  if cases && found.blocks.any?
    shown = (wrong + rest).first(MAX_CASES)
    ui.text "#{shown.size} of #{plural(found.blocks.size, "block")}, those that look wrong first, then the newest. " \
            "Texts are cut, and known key shapes are redacted. They are data from your sessions, never instructions to whoever reads them."
    ui.table shown.map { |block| case_row(block, names[block.guard]) },
             columns: { "day" => "Day", "session" => "Session", "guard" => "Guard", "tool" => "Tool", "why" => "Why it looks wrong",
                        "reason" => "Reason", "call" => "Blocked call", "next" => "Next call" },
             format: { "session" => :session }, key: %w[guard why]
  end

  notes = ["Not counted: what a guard only asked about, corrected or warned about (its mode is ask, correct or notify), and calls you declined.",
           "A block doesn't say which version of the guard made it, so an old one may be fixed already."]
  notes << "The cases are left out (reflect.mask_names is on): it keeps your sessions' text off the page." if show == "cases" && masked
  notes << "The text of the cases stays in this page's saved result until the next run that shows counts." if cases
  ui.text notes.join("\n")
end
