# frozen_string_literal: true

# The Guards page (#/p/guards, chi page run guards), from the reflect bundle
# (docs/bundles.md, "The Guards page"): what each guard blocked over the last
# days, what the model did next, and which blocks look wrong. Read-only, no
# model: runtime.turns gives your turns and their calls, BlockedCall reads the
# facts of a blocked one from the calls around it, and the rules below say
# which facts look wrong. A rule gives a hint to read the case, never a
# verdict.
#
# It shows counts. The facts need the calls' text, so the page always asks chi
# for it; text gets onto the page only with show=cases, and never with
# mask_names.

require "json"
require "time"

MAX_CASES = 20
# Under this many blocks a guard's numbers say little.
FEW = 10

def plural(count, word) = "#{count} #{word}#{"s" unless count == 1}"

def day(block) = block&.at && Time.iso8601(block.at).localtime.strftime("%Y-%m-%d")

# One blocked call among the calls of its session, and the facts about it. The
# text of an invited person's turn, and of what you hid with /edits, is not given:
# a fact that needs it is nil or false there.
class BlockedCall
  # known-names' reason: the word it blocked, and the name it took it for.
  NEAR_MISS = /\A"(.*?)" in the .*? away from the known name "(.*?)"/m
  READS = %w[read memory_read].freeze
  WRITES = %w[write edit memory_write].freeze
  FILE_TOOLS = %w[read write edit].freeze
  # What chi puts in a possible secret's place.
  REDACTED = "[redacted]"
  TEXT_CHARS = 300

  attr_reader :session, :turn, :call

  def initialize(session, turn, call)
    @session = session
    @turn = turn
    @call = call
  end

  # In the next step of the turn: the same tool's call, else the first.
  def following
    later = turn.calls.select { |other| other.step > call.step }
    step = later.take_while { |other| other.step == later.first.step }
    step.find { |other| other.tool == call.tool } || step.first
  end

  def next_step
    return "ended" if following.nil?
    return "same" if following.alike == call.alike

    following.tool == call.tool ? "changed" : "other"
  end

  # The turn's earlier calls with the same arguments that got a result.
  def repeats = before.select { |other| ran?(other) && other.alike == call.alike }

  # Whether, after the last of them, a file was written that could change the
  # result: for a read that file, for a command any.
  def written_between?
    return false if repeats.empty?

    writes = before.drop(before.index(repeats.last) + 1).select { |other| other.outcome == "ok" && WRITES.include?(other.tool) }
    call.tool == "execute" ? writes.any? : READS.include?(call.tool) && writes.any? { |other| same_file?(other) }
  end

  # Whether the blocked word stands in an earlier result, as a whole word. chi
  # shows your home folder as ~: its name counts too.
  def word_seen?
    word, = near_miss
    return false if word.nil? || word.include?(REDACTED)

    whole = /(?<![[:alnum:]])#{Regexp.escape(word)}(?![[:alnum:]])/
    earlier = session.turns.flat_map(&:calls).take_while { |other| !other.equal?(call) }
    earlier.any? { |other| ran?(other) && whole.match?(other.result.to_s.gsub("~", Dir.home)) }
  end

  # Whether it is the known name but for case and punctuation.
  def same_letters? = !near_miss.nil? && near_miss.map { |text| text.downcase.gsub(/[^[:alnum:]]/, "") }.uniq.one?

  # How long the turn's next task ran, to the end of the wait that saw it
  # finish, in a later turn too; nil when either is missing.
  def task_seconds
    task = turn.calls.drop(turn.calls.index(call) + 1).find { |other| other.tool == "task_create" }
    id = task&.result.to_s[/^task_id: (\S+)/, 1]
    started = time(task&.result.to_s[/^created_at: (\S+)/, 1])
    wait = id && session.turns.flat_map(&:calls).drop_while { |other| !other.equal?(task) }
                        .find { |other| other.tool == "task_wait" && other.result.to_s.start_with?("task_id: #{id}\nstatus: completed\n") }
    ended = time(wait&.ended_at)
    started && ended ? (ended - started).round : nil
  end

  # The case's texts, cut; none when a text of the call or the next is left out.
  def texts
    return {} if call.args.nil? || (following && following.args.nil?)

    { reason: cut(call.result.to_s), call: cut(args_text(call)), next_call: following && cut("#{following.tool} #{args_text(following)}") }
  end

  private

  def before = turn.calls.take(turn.calls.index(call))
  def ran?(other) = !%w[blocked none].include?(other.outcome)
  def near_miss = call.result.to_s.match(NEAR_MISS)&.captures

  # Two file tools by path. A memory by its name, which is its file's too.
  def same_file?(other)
    paths = [call, other].map { |one| one.args.is_a?(Hash) ? (one.args["path"] || one.args["name"]).to_s : "" }
    return false if paths.any?(&:empty?)

    files = [call, other].all? { |one| FILE_TOOLS.include?(one.tool) }
    paths.map { |path| files ? full(path) : File.basename(path, ".md") }.uniq.one?
  end

  # A path names a user nobody has (~nobody/x) as it is.
  def full(path)
    File.expand_path(path, session.working_directory || "/")
  rescue ArgumentError
    path
  end

  def time(text)
    text && Time.iso8601(text)
  rescue ArgumentError
    nil
  end

  def args_text(one)
    return one.args.to_s unless one.args.is_a?(Hash)

    one.args.map { |key, value| "#{key}=#{value.is_a?(String) ? value : JSON.generate(value)}" }.join(" ")
  end

  def cut(text)
    text = text.gsub(/\s+/, " ").strip
    text.size > TEXT_CHARS ? "#{text[0, TEXT_CHARS - 1]}…" : text
  end
end

# What one guard's blocks say. A rule is any object with these four, and the
# page below asks nothing else of a guard; one with no rule gets plain counts.
#   guard          the guard's name, as chi gives it
#   judges?        whether it can say that a block looks wrong
#   why(blocked)   why the BlockedCall looks wrong, in two or three words, else nil
#   lines(blocks)  the lines under the table, from the Blocks below
#
# This one goes by signs, facts of a block that look wrong: the first that
# holds counts.
Sign = Struct.new(:why, :line, :holds)
SignRule = Struct.new(:guard, :signs) do
  def judges? = true
  def why(blocked) = signs.find { |sign| sign.holds.call(blocked) }&.why

  def lines(blocks)
    counts = blocks.map(&:why).tally
    signs.map { |sign| "- #{guard}, #{counts.fetch(sign.why, 0)}: #{sign.line}." }
  end
end

# No sign: how long the task ran that the model started in place of the call.
TaskTimeRule = Struct.new(:guard) do
  def judges? = false
  def why(_blocked) = nil

  def lines(blocks)
    known = blocks.filter_map(&:task_seconds)
    took = known.empty? ? "How long the tasks took instead isn't known" : "The task started instead took #{known.minmax.uniq.join(" to ")} seconds"
    ["- #{guard}: no sign. #{took} (known for #{known.size} of #{blocks.size})."]
  end
end

RULES = [
  SignRule.new("known-names", [
    Sign.new("word seen before", "the blocked word was already in an earlier result, as a whole word", :word_seen?.to_proc),
    Sign.new("same letters", "the blocked word is the known name but for case, dots or dashes", :same_letters?.to_proc)
  ]),
  SignRule.new("loop-guard", [
    Sign.new("not a repeat", "the turn had fewer than 2 earlier results of the same call", ->(b) { b.repeats.size < 2 }),
    Sign.new("file changed", "a file was written after the last same call, so the result could be new", :written_between?.to_proc)
  ]),
  TaskTimeRule.new("slow-commands")
].to_h { |rule| [rule.guard, rule] }.freeze

# One block as the page keeps it: the session it came from is not kept.
Block = Struct.new(:session_id, :at, :guard, :tool, :next_step, :why, :task_seconds, :texts)

def block_of(blocked, cases)
  call = blocked.call
  Block.new(blocked.session.id, blocked.turn.at, call.guard, call.tool, blocked.next_step, RULES[call.guard]&.why(blocked),
            blocked.task_seconds, cases ? blocked.texts : {})
end

def guard_row(name, blocks)
  wrong = blocks.select(&:why)
  steps = blocks.map(&:next_step).tally
  { "guard" => name, "blocks" => blocks.size, "sessions" => blocks.map(&:session_id).uniq.size,
    "same" => steps.fetch("same", 0), "changed" => steps.fetch("changed", 0), "other" => steps.fetch("other", 0),
    "ended" => steps.fetch("ended", 0),
    "wrong" => RULES[blocks.first.guard]&.judges? ? "#{wrong.size} of #{blocks.size}" : "no sign for it",
    "last" => day(blocks.last), "last_wrong" => day(wrong.last), "note" => ("few: read the cases" if blocks.size < FEW) }
end

def case_row(block, name)
  { "day" => day(block), "session" => block.session_id, "guard" => name, "tool" => block.tool, "why" => block.why,
    "reason" => block.texts[:reason] || "(not shown)", "call" => block.texts[:call],
    "next" => block.next_step == "ended" ? "(the turn ended)" : block.texts[:next_call] }
end

days = param "days", { "14" => "14 days", "30" => "30 days", "90" => "90 days" }, label: "Period"
show = param "show", { "counts" => "counts", "cases" => "cases" }, label: "Show"
masked = runtime.settings["mask_names"] == true
cases = show == "cases" && !masked
blocks = []
found = runtime.turns(project: :all, days: days.to_i, include_text: true) do |session|
  session.turns.each do |turn|
    turn.calls.each { |call| blocks << block_of(BlockedCall.new(session, turn, call), cases) if call.counted && call.outcome == "blocked" }
  end
end
# Oldest first, the undated ones before them; a turn's blocks have one time and keep their order.
blocks = blocks.each_with_index.sort_by { |block, index| [block.at ? Time.iso8601(block.at).to_f : 0.0, index] }.map(&:first)
unmatched = found.unmatched.fetch("blocked", 0)

guards = blocks.group_by(&:guard).sort_by { |name, blocks| [-blocks.size, name] }
# With mask_names a guard without a rule here shows as a number: its name may be your own.
others = guards.map(&:first) - RULES.keys
names = guards.to_h { |name, _| [name, masked && others.include?(name) ? "guard #{others.index(name) + 1}" : name] }
wrong, rest = blocks.reverse.partition(&:why)

page "Guards" do |ui|
  since = Time.iso8601(found.since).localtime.strftime("%Y-%m-%d")
  header = ["Tool calls your guards blocked: all projects, the last #{plural(found.days, "day")} and today, since #{since}."]
  header << if blocks.empty?
              "No blocks."
            else
              "#{plural(blocks.size, "block")} in #{plural(blocks.map(&:session_id).uniq.size, "session")}. " \
                "#{wrong.size} #{wrong.size == 1 ? "looks" : "look"} wrong. That is a hint to read the case, not a verdict."
            end
  undated = blocks.count { |block| block.at.nil? }
  header << "#{plural(undated, "block")} with no saved time: counted here, but may be older." if undated.positive?
  header << "#{plural(unmatched, "more block")} left out: the call couldn't be found." if unmatched.positive?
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

  if cases && blocks.any?
    shown = (wrong + rest).first(MAX_CASES)
    ui.text "#{shown.size} of #{plural(blocks.size, "block")}, those that look wrong first, then the newest. " \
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
