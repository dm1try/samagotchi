# frozen_string_literal: true

# The agent-status bundle (docs/bundles.md, The agent-status bundle): the
# agent keeps one line about where the session stands in chi web's session
# bar (ctx.chips), e.g. "specs: 3 of 5 green · 2m".
#
# One tool, status_set (declare: :kit: only a session that adds it, with
# --tool status_set, /toolkit add status_set or a kit's add:, declares it;
# every other session's prompt stays as it was). Its state is the chip's
# look: working (ok, a dot), waiting for you (warn, a dot), blocked (error,
# a dot), done (ok, no dot). The chip's age ticks from the last set, so a
# line the agent stopped updating shows how old it is. Its card holds the
# agent's few lines and one button, Clear (/agent-status clear).
#
# The tool is the owner's (privilege: agent-status.set): a call on a
# non-owner's turn is refused before anyone is asked.
#
# /agent-status prints the line, its state, age and body; /agent-status
# clear removes it. anytime: Clear works mid-turn and from the chip.
require "time"

class Plugin
  CHIP = "status"
  TOOL = "status_set"
  COMMAND = "/agent-status"
  # The agent's state → the chip's look and dot.
  STATES = {
    "working" => { state: :ok, dot: true },
    "waiting" => { state: :warn, dot: true },
    "blocked" => { state: :error, dot: true },
    "done" => { state: :ok, dot: false }
  }.freeze
  MAX_BODY = 600
  USAGE = "usage: /agent-status [clear]"

  DESCRIPTION = <<~TEXT.strip.tr("\n", " ")
    Set one short line in the user's session bar saying where this work stands. Set it when multi-step work starts,
    when what you wait for changes, and when you finish. Send it in the same batch as your other tool calls, never as
    a call on its own; don't use it for questions with one answer. Write what a person glancing at the session needs:
    where you are and what's next.
  TEXT

  PARAMS = {
    label: { type: "string", required: true,
             description: "One line, at most 40 characters: where you are (\"specs: 3 of 5 green\")" },
    state: { type: "string", enum: STATES.keys,
             description: "working (default), waiting (for the user), blocked, or done" },
    body: { type: "string", description: "Optional: a few lines of markdown, what's done and what's next (max 600 chars)" }
  }.freeze

  def register(chi)
    chi.tool TOOL, DESCRIPTION, params: PARAMS, declare: :kit, privilege: "agent-status.set",
                                label: "setting status", preview: ->(args) { one_line(args["label"]) } do |args, ctx|
      set(args, ctx)
    end
    chi.command(COMMAND, "show the agent's status line, or clear it: /agent-status, /agent-status clear",
                anytime: true) do |args, ctx|
      command(args, ctx)
    end
  end

  # One line as the chip shows it: control characters and runs of
  # whitespace made one space, cut at 40.
  def self.one_line(text) = text.to_s.gsub(/[[:cntrl:]]/, " ").gsub(/\s+/, " ").strip[0, 40]

  private

  def one_line(text) = self.class.one_line(text)

  def set(args, ctx)
    label = one_line(args["label"])
    return "Error: label is required (one line, at most 40 characters)" if label.empty?

    state = (args["state"] || "working").to_s.strip.downcase
    state = "working" if state.empty?
    look = STATES[state]
    return "Error: state must be one of #{STATES.keys.join(", ")}, not #{state[0, 40].inspect}" unless look

    ctx.chips.set(CHIP, label: label, state: look[:state], dot: look[:dot], title: "the agent's status",
                        body: cut(args["body"].to_s.strip), at: Time.now,
                        actions: [{ label: "Clear", command: "#{COMMAND} clear" }])
    "status: #{ctx.chips.list.dig(CHIP, :label) || label} (#{state})"
  end

  def cut(body) = body.length > MAX_BODY ? "#{body[0, MAX_BODY - 1]}…" : body

  def command(args, ctx)
    case args.to_s.strip.downcase
    when "" then show(ctx)
    when "clear" then ctx.chips.remove(CHIP) ? "agent-status: cleared" : "agent-status: no status set"
    else USAGE
    end
  end

  def show(ctx)
    chip = ctx.chips.list[CHIP]
    return "agent-status: no status set" unless chip

    line = "agent-status: #{chip[:label]} (#{state_name(chip)}#{age(chip[:at])})"
    body = chip[:body].to_s
    body.empty? ? line : "#{line}\n\n#{body}"
  end

  # The agent's state word back from the chip's look and dot.
  def state_name(chip)
    STATES.find { |_name, look| look[:state].to_s == chip[:state].to_s && look[:dot] == chip[:dot] }&.first || chip[:state]
  end

  # ", set 3m ago" from the chip's ISO 8601 time; "" without one.
  def age(at)
    return "" unless at

    seconds = [Time.now - Time.iso8601(at.to_s), 0].max.to_i
    text = if seconds < 60 then "#{seconds}s"
           elsif seconds < 3600 then "#{seconds / 60}m"
           elsif seconds < 86_400 then "#{seconds / 3600}h"
           else "#{seconds / 86_400}d"
           end
    ", set #{text} ago"
  rescue ArgumentError
    ""
  end
end
