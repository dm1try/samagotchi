# frozen_string_literal: true

require "samagotchi/log_line"

# Reads the debug log a test's real workers wrote and says what it breaks:
# every turn, question, command, message and worker that began has its end,
# also over a worker the test killed (the next one's repair). A clean log is
# not the whole answer: check the conversation on disk too.
#
#   witness = LogWitness.new(path, killed: [pid])
#   witness.breaks   # [Break], none when all rules hold
#   witness.checked  # { rule => times it had something to check }
#   witness.to_s     # each break with its records, then the end of the log
#
# killed: the pids the test ended with KILL. Such a worker needs no stop, but
# what it left open still needs its repair. The records are read in the
# file's order; their times are never compared. The event names and id fields
# below are a contract with lib: docs/testing.md, "The log as a witness".
class LogWitness
  RULES = {
    turn_ends: "a started turn ends once",
    one_turn: "one turn at a time in a session",
    question_ends: "a question is answered, cancelled or dropped",
    command_ends: "a queued command ran or was dropped",
    message_taken: "a queued message was taken once: started, merged or withdrawn",
    worker_ends: "a worker that started stopped, or the test killed it",
    one_worker: "one worker at a time in a session",
    saves_continue: "a save goes on from the count of the save before"
  }.freeze
  TAIL_LINES = 60

  Break = Data.define(:rule, :sid, :why, :records)

  attr_reader :breaks, :checked

  def initialize(path, killed: [])
    @path = path
    @killed = Array(killed)
    @breaks = []
    @checked = Hash.new(0)
    records = File.open(path) { |io| Samagotchi::LogLine.each_record(io).to_a }
    started = records.select { |r| r.tag == "worker" && r.event == "start" }.map(&:pid)
    (@killed - started).each { |pid| broken(:worker_ends, nil, "killed pid #{pid} never started a worker") }
    records.group_by(&:sid).each { |sid, own| Life.new(self, sid).read(own) if sid }
  end

  def killed?(pid) = @killed.include?(pid)
  def held(rule) = @checked[rule] += 1
  def broken(rule, sid, why, *records) = @breaks << Break.new(rule: rule, sid: sid, why: why, records: records.compact)

  def to_s
    found = @breaks.map do |b|
      ["#{RULES.fetch(b.rule)}: #{b.why}#{" (session #{b.sid})" if b.sid}", *b.records.map { |r| "    #{line(r)}" }].join("\n")
    end
    [*found, "The end of the log:", *File.readlines(@path, chomp: true).last(TAIL_LINES)].join("\n")
  end

  private

  def line(record) = [record.ts, "pid=#{record.pid}", record.event, *record.fields.map { |k, v| "#{k}=#{v}" }].join(" ")

  # One session's records in order, and what is open so far.
  class Life
    def initialize(witness, sid)
      @witness = witness
      @sid = sid
      @workers = {}
      @had_worker = false
      @turn = @last_turn = @last_save = nil
      @questions = {}
      @commands = {}
      @messages = {}
      @ran = {}
    end

    def read(records)
      records.each { |r| step(r, r.fields) }
      broken(:turn_ends, "it has no end", @turn) if @turn
      @questions.each_value { |r| broken(:question_ends, "nothing ended it", r) }
      # A command waits in the worker's memory only: it may go with a kill.
      @commands.each_value { |r| broken(:command_ends, "it never ran", r) unless @witness.killed?(r.pid) }
      @messages.each_value { |r| broken(:message_taken, "no turn took it", r) }
      @workers.each_value { |r| broken(:worker_ends, "it has no stop", r) unless @witness.killed?(r.pid) }
    end

    private

    def held(rule) = @witness.held(rule)
    def broken(rule, why, *records) = @witness.broken(rule, @sid, why, *records)

    def step(record, fields)
      case record.event
      when "start" then worker_started(record) if record.tag == "worker"
      # signal_grace_expired: it gave up on a stuck turn and leaves with no stop.
      when "stop", "signal_grace_expired" then worker_stopped(record) if record.tag == "worker"
      when "turn_started" then turn_started(record, fields)
      when "turn_completed", "turn_canceled", "turn_failed" then turn_ended(record)
      when "interrupted_turn_settled" then turn_settled(record, fields)
      when "question_requested" then @questions[fields["id"]] = record
      when "question_answered", "question_cancelled", "dead_question_dropped" then close(@questions, :question_ends, fields["id"])
      when "command_queued" then @commands[fields["command_id"]] = record
      when "command_ran" then close(@commands, :command_ends, fields["command_id"])
      when "turn_enqueued" then @messages[fields["enqueued_id"]] = record
      when "turn_dequeued" then close(@messages, :message_taken, fields["enqueued_id"])
      when "input_merged" then fields["enqueued_ids"].to_s.split(",").each { |id| close(@messages, :message_taken, id) }
      # What a killed worker had claimed: its next one says it is in the cut
      # turn, or shows it; one it queued again has its turn's start to come.
      when "left_input" then close(@messages, :message_taken, fields["enqueued_id"]) if %w[merged shown].include?(fields["fate"])
      # The message a worker crashed on: one it kept has its turn to come.
      when "crashed_input" then close(@messages, :message_taken, fields["enqueued_id"]) if fields["fate"] == "dropped"
      when "save_shape" then saved(record, fields)
      end
    end

    # An end of what this log never opened (a message sent as a file has no
    # turn_enqueued) checks nothing.
    def close(open, rule, id) = open.delete(id) && held(rule)

    def worker_started(record)
      before = @workers.values.last
      if before && !@witness.killed?(before.pid)
        broken(:one_worker, "the worker before has not stopped", before, record)
      elsif @had_worker
        held(:one_worker)
      end
      @had_worker = true
      @workers[record.pid] = record
    end

    def worker_stopped(record)
      return broken(:worker_ends, "the test says it killed this worker", record) if @witness.killed?(record.pid)

      close(@workers, :worker_ends, record.pid)
    end

    def turn_started(record, fields)
      broken(:one_worker, "a turn of no running worker", record) unless @workers.key?(record.pid)
      if @turn
        broken(:one_turn, "the turn before has not ended", @turn, record)
      elsif @last_turn
        held(:one_turn)
      end
      @turn = @last_turn = record
      message_started(record, fields["enqueued_id"]) if fields["enqueued_id"] && !fields["continue"] && !fields["resumed"]
    end

    # (A continued turn has its first turn's enqueued_id.)
    def message_started(record, id)
      broken(:message_taken, "it ran twice", @ran[id], record) if @ran.key?(id)
      @ran[id] = record
      close(@messages, :message_taken, id)
    end

    def turn_ended(record)
      if @turn && @turn.pid == record.pid
        held(:turn_ends)
        @turn = nil
      elsif record.event != "turn_failed" # a prompt that failed before its turn began has no start
        broken(:turn_ends, "an end of no open turn", @last_turn, record)
      end
    end

    def turn_settled(record, fields)
      id = fields["turn_id"]
      return broken(:turn_ends, "it had ended before", @last_turn, record) if @turn.nil? && id && turn_id(@last_turn) == id
      return broken(:turn_ends, "the settle names another turn", @turn, record) if @turn && turn_id(@turn) != id

      # With no open turn: killed after its first save, before turn_started.
      held(:turn_ends)
      @turn = nil
      @ran[fields["enqueued_id"]] ||= record
      close(@messages, :message_taken, fields["enqueued_id"])
    end

    def turn_id(record) = record&.fields&.fetch("turn_id", nil)

    def saved(record, fields)
      if @last_save && fields["saved"]
        count = @last_save.fields["count"]
        if count == fields["saved"]
          held(:saves_continue)
        else
          broken(:saves_continue, "#{fields["saved"]} messages were on disk, the save before wrote #{count}", @last_save, record)
        end
      end
      @last_save = record
    end
  end
  private_constant :Life
end
