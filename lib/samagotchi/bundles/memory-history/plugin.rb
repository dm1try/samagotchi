# frozen_string_literal: true

require "fileutils"
require "samagotchi/commands/params"
require "samagotchi/git_env"
require "samagotchi/process_group"

# Commits every change of a memory or a skill to a git repo of the bundle's
# own, with when, who and what (docs/bundles.md, "The memory-history bundle":
# the lines of a commit are a contract there).
#
#   tool     a memory_write, write or edit made this change
#   turn     seen at the end of a turn (a shell command, another program)
#   outside  seen at a turn's start, or just before a tool writes the same file
#   start    the first commit: everything as it was
#
# Only a tool commit knows who made the change; the others say who saw it. So
# a change this plugin misses (a busy lock, a failure, a reload in the middle
# of a call) isn't lost: the next scan commits it with less to say about it.
#
# /memory-history reads the history and forgets a memory (command.rb).
#
# A failure never reaches the tool call or the turn, and doesn't slow every
# later one: the plugin rests for a while after it. A file it can't read is no
# failure: it is left out, said once, and the others are recorded.
class Plugin
  WRITERS = %w[memory_write write edit].freeze

  # Seconds without a try after another worker held the lock too long, and
  # after a failure.
  REST_BUSY = 10
  REST_FAILED = 60

  # Files named in one line about what is left out.
  NAMES_SHOWN = 5

  def initialize(_settings = {})
    @resting_until = 0
    @warned = false
    # The files said to be left out.
    @left_out = []
    @tidied = false
    # The writing call that runs now ({tool:, paths:}): calls run one at a time.
    @pending = nil
    @in_turn = false
  end

  def register(chi)
    chi.on(:before_turn) { |_event, ctx| before_turn(ctx) }
    chi.on(:before_tool_call) { |event, ctx| before_tool_call(event, ctx) }
    chi.on(:after_tool_call) { |event, ctx| after_tool_call(event, ctx) }
    chi.on(:after_turn) { |_event, ctx| after_turn(ctx) }
    chi.command("/memory-history", "how your memories changed: status, log, diff, export, forget", anytime: true) do |args, ctx|
      command(args, ctx)
    end
  end

  private

  def before_turn(ctx)
    # A failed turn has no :after_turn: its own changes are in this commit then.
    unfinished = @in_turn
    @in_turn = true
    @pending = nil
    recording(ctx) do |history|
      history.record("outside", { **seen_by(ctx), "Turn-before" => ("unfinished" if unfinished) })
    end
  end

  def before_tool_call(event, ctx)
    @pending = nil
    tool = event[:call][:name].to_s
    return unless WRITERS.include?(tool)

    recording(ctx) do |history|
      paths = event[:targets][:paths].select { |path| history.holds?(path) }
      next [] if paths.empty?

      @pending = { tool: tool, paths: paths }
      # What is there already isn't this call's.
      history.record("outside", seen_by(ctx), targets: paths)
    end
  end

  def after_tool_call(event, ctx)
    pending = @pending
    @pending = nil
    return unless pending && pending[:tool] == event[:tool]

    lines = { "Session" => ctx.session_id, "Model" => ctx.model, "Tool" => pending[:tool], "Tool-Id" => event[:tool_id],
              "Author" => ctx.turn_author || "owner" }
    recording(ctx) { |history| history.record("tool", lines, targets: pending[:paths]) }
  end

  def after_turn(ctx)
    @in_turn = false
    recording(ctx) { |history| history.record("turn", { **seen_by(ctx), "Seen-by-model" => ctx.model }) }
    tidy(ctx) unless @tidied
  end

  def seen_by(ctx) = { "Seen-by-session" => ctx.session_id }

  # Once in a worker, after its first turn: the answer is there by then.
  def tidy(ctx)
    @tidied = true
    recording(ctx) do |history|
      from = now
      packed = history.tidy
      ctx.log.info(:memory_history_tidied, objects: packed, ms: ms_since(from)) if packed
      []
    end
  end

  # Not #recording: a rest after a failure is for the hooks, and the user
  # reads the failure as the answer.
  def command(args, ctx)
    memories = ctx.project.system_memories_dir
    return "no memories folder yet: #{memories}" unless File.directory?(memories)

    Command.new(ctx, History.new(ctx.data_dir, memories, session_id: ctx.session_id)).run(args)
  rescue History::Busy, Git::Error, SystemCallError => e
    raise Samagotchi::Plugin::CommandError, e.message
  end

  # Runs the block with the history and logs the commits it returns.
  def recording(ctx)
    return if now < @resting_until

    memories = ctx.project.system_memories_dir
    return unless File.directory?(memories)

    from = now
    history = History.new(ctx.data_dir, memories, session_id: ctx.session_id)
    commits = yield history
    commits.each do |commit|
      ctx.log.info(:memory_history_commit, source: commit.source, files: commit.files, commit: commit.id, ms: ms_since(from))
      failed(ctx, commit.problem) if commit.problem
    end
    left_out(ctx, history.left_out)
  rescue History::Busy
    rest(REST_BUSY)
    ctx.log.info(:memory_history_busy, ms: ms_since(from))
  rescue StandardError => e
    rest(REST_FAILED)
    failed(ctx, e.message)
  end

  # Says it once in a worker for each file.
  def left_out(ctx, paths)
    paths -= @left_out
    return if paths.empty?

    @left_out += paths
    names = paths.first(NAMES_SHOWN).join(", ").scrub("?")
    names += " and #{paths.size - NAMES_SHOWN} more" if paths.size > NAMES_SHOWN
    ctx.log.warn(:memory_history_left_out, files: paths.size, paths: names)
    ctx.notify("the memory history leaves out #{names}: no right to read #{paths.size > 1 ? "them" : "it"}", level: :warn)
  end

  def failed(ctx, why)
    ctx.log.warn(:memory_history_failed, error: why)
    return if @warned

    @warned = true
    ctx.notify("the memory history missed something: #{why}. Your memories are saved as always.", level: :warn)
  end

  def rest(seconds) = @resting_until = now + seconds

  def ms_since(from) = ((now - from) * 1000).round

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
