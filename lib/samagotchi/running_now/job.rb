# frozen_string_literal: true

require "time"
require_relative "../redact"

module Samagotchi
  # What a session is doing right now, one source per kind of work
  # (docs/internals/bridge.md, Running now): Turn, Shell, Tasks, Init, Services. A source answers
  # #jobs, what runs (Array<Job>; it only reads), and #stop(id, …), which
  # stops one and says what came of it (StopResult). It gets what it needs
  # through lookups, called at use, and holds no Engine and no Bridge.
  #
  # RunningNow itself (running_now.rb) is all of them as one list.
  class RunningNow
    # One thing that runs:
    #
    # id: its source's prefix and the raw id its stop takes ("turn:<turn
    #   id>", "command:<command id>", "task:<task id>"); a turn's running
    #   tool call is "step:…" and has no stop of its own;
    # backend: :process or :thread, what does the work;
    # actor: who started it: "model", an author who isn't the owner
    #   (Speaker.sender_author, "p:<id>"), else what sent it
    #   (ClientId.origin: "client" the user, "reminder", "task"…); a
    #   setup's or a service's bundle;
    # label: one line, always through Redact and then cut to LABEL_CHARS;
    # state: :running, :stopping (a stop was asked for), or :unknown (it may
    #   run, chi can't tell: never with a stop);
    # elapsed_ms: how long it has run, nil when its start isn't known (no
    #   wall time: a reader adds its own clock);
    # parent: the id of the job it is a part of, or nil;
    # blocks: what waits for it, :message (the user's next one), :turn or nil;
    # waits_for: what it waits for instead of working, or nil: "task:<id>",
    #   "session:<id or prefix>", "delegate" or "session" (its id isn't
    #   known), "answer" (the user's), "relay:<parent session id>" (a question
    #   passed up to the parent session);
    # stop: whether its source can stop it;
    # pid: its process, only when chi knows it is still that process;
    # tool: a step's tool, else nil;
    # step: a turn's current step (its last part's iteration), else nil;
    # unreadable: a task whose record can't be read (its command isn't known).
    #
    # It holds data, no words: those are Words'.
    Job = Data.define(:id, :backend, :actor, :label, :state, :elapsed_ms, :parent, :blocks, :waits_for, :stop, :pid, :tool, :step,
                      :unreadable) do
      def initialize(id:, backend:, actor:, label:, state: :running, elapsed_ms: nil, parent: nil, blocks: nil, waits_for: nil,
                     stop: false, pid: nil, tool: nil, step: nil, unreadable: false)
        super(id: id, backend: backend, actor: actor, label: self.class.label(label), state: state, elapsed_ms: elapsed_ms,
              parent: parent, blocks: blocks, waits_for: waits_for, stop: stop, pid: pid, tool: tool, step: step,
              unreadable: unreadable)
      end

      # +text+ as a label: redacted before the cut, so no cut leaves half a
      # secret Redact would no longer know.
      def self.label(text)
        line = Redact.text(text.to_s.scrub, Redact::Viewer.new).gsub(/\s+/, " ").strip
        line.length > self::LABEL_CHARS ? "#{line[0, self::LABEL_CHARS - 1]}…" : line
      end

      # Milliseconds from an iso8601 +text+ (a record's or an event's wall
      # time) to +now+; nil when it doesn't parse.
      def self.elapsed_ms(text, now: Time.now)
        [((now - Time.iso8601(text.to_s)) * 1000).round, 0].max
      rescue ArgumentError
        nil
      end
    end
    # The longest label, its "…" included.
    Job::LABEL_CHARS = 200
  end
end
