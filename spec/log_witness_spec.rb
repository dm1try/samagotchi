# frozen_string_literal: true

require "tmpdir"
require "samagotchi/log_line"
require "support/log_witness"

RSpec.describe LogWitness do
  # One line of worker +pid+, as Log writes it.
  def line(pid, tag, event, **fields)
    Samagotchi::LogLine.format(Samagotchi::LogLine::Record.new(ts: Time.at(0), level: "INFO", tag: tag, pid: pid, sid: "5c7fd0b3", event: event,
                                                               fields: fields))
  end

  # Worker 10 answers a question, runs t1, and is killed in t2 with a question
  # open and two messages queued. Worker 11 repairs that and stops in t3.
  let(:good) do
    [
      line(10, :worker, "start"),
      line(10, :worker, "save_shape", shape: "new", count: 1),
      line(10, :turn, "turn_started", turn_id: "t1", enqueued_id: "m1"),
      line(10, :turn, "question_requested", id: "q1"),
      line(10, :turn, "question_answered", id: "q1"),
      line(10, :turn, "turn_completed"),
      line(10, :worker, "save_shape", shape: "append", saved: 1, count: 3),
      line(10, :turn, "turn_started", turn_id: "t2", enqueued_id: "m2"),
      line(10, :turn, "turn_enqueued", enqueued_id: "m3"),
      line(10, :turn, "turn_enqueued", enqueued_id: "m4"),
      line(10, :turn, "question_requested", id: "q2"),
      line(11, :worker, "start"),
      line(11, :worker, "interrupted_turn_settled", turn_id: "t2", enqueued_id: "m2"),
      line(11, :worker, "dead_question_dropped", id: "q2"),
      line(11, :worker, "save_shape", shape: "append", saved: 3, count: 5),
      line(11, :turn, "turn_started", turn_id: "t3", enqueued_id: "m3"),
      line(11, :turn, "input_merged", count: 1, enqueued_ids: "m4"),
      line(11, :turn, "command_queued", command_id: "c1"),
      line(11, :turn, "turn_canceled", reason: "signal"),
      line(11, :turn, "command_ran", command_id: "c1", status: "dropped"),
      line(11, :worker, "stop", reason: "stopped")
    ]
  end

  def witness(lines, killed: [10])
    Dir.mktmpdir do |dir|
      path = File.join(dir, "chi.log")
      File.write(path, lines.join)
      described_class.new(path, killed: killed)
    end
  end

  def broken(lines, **) = witness(lines, **).breaks.map(&:rule).uniq

  def without(pattern) = good.grep_v(pattern).tap { |left| expect(left.size).to eq(good.size - 1) }

  def edited(pattern, replacement)
    good.map { |text| text.sub(pattern, replacement) }.tap { |lines| expect(lines).not_to eq(good) }
  end

  it "finds nothing in a good life with a declared kill, and checks every rule" do
    found = witness(good)

    expect(found.breaks).to be_empty
    expect(found.checked.keys).to match_array(described_class::RULES.keys)
  end

  it "finds each rule's break" do
    expect(broken(without(/turn_completed/))).to eq(%i[one_turn])
    expect(broken(without(/turn_canceled/))).to eq(%i[turn_ends])
    expect(broken(without(/interrupted_turn_settled/))).to eq(%i[one_turn])
    expect(broken(without(/question_answered/))).to eq(%i[question_ends])
    expect(broken(without(/dead_question_dropped/))).to eq(%i[question_ends])
    expect(broken(without(/command_ran/))).to eq(%i[command_ends])
    expect(broken(without(/input_merged/))).to eq(%i[message_taken])
    expect(broken(without(/ stop /))).to eq(%i[worker_ends])
    expect(broken(without(/pid=11 .* start$/))).to eq(%i[one_worker])
    expect(broken(edited("saved=3", "saved=2"))).to eq(%i[saves_continue])
  end

  it "finds a message that ran twice and a turn that ended twice, by its own end or by a settle" do
    expect(broken(edited("turn_id=t3 enqueued_id=m3", "turn_id=t3 enqueued_id=m1"))).to eq(%i[message_taken])
    settled_only = without(/turn_started turn_id=t2/).map { |text| text.sub("turn_id=t3 enqueued_id=m3", "turn_id=t3 enqueued_id=m2") }
    expect(broken(settled_only)).to eq(%i[message_taken])
    expect(broken(good.flat_map { |text| text.include?("turn_completed") ? [text, text] : [text] })).to eq(%i[turn_ends])
    completed = good.dup.insert(11, line(10, :turn, "turn_completed"))
    expect(broken(completed)).to eq(%i[turn_ends])
  end

  it "takes a continued turn's message for the one it continues, not for a second run" do
    continued = good.dup.insert(6, line(10, :turn, "turn_started", turn_id: "t1b", enqueued_id: "m1", continue: true), line(10, :turn, "turn_completed"))

    expect(broken(continued)).to be_empty
  end

  it "takes a claimed message its next worker found merged or shows for taken, and waits for the turn of one it queued again" do
    fates = %w[merged shown queued].to_h do |fate|
      left = line(11, :worker, "left_input", fate: fate, enqueued_id: "m4")
      [fate, witness(good.map { |l| l.include?("input_merged") ? left : l }).breaks.map(&:rule)]
    end
    expect(fates).to eq("merged" => [], "shown" => [], "queued" => [:message_taken])
  end

  it "doesn't believe a kill that isn't declared, nor one of a pid that stopped or never started" do
    expect(broken(good, killed: [])).to eq(%i[one_worker worker_ends])
    expect(broken(good, killed: [10, 11])).to eq(%i[worker_ends])
    expect(broken(good, killed: [10, 12])).to eq(%i[worker_ends])
  end

  it "prints the rule, the session, the records and the end of the log" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "chi.log")
      File.write(path, without(/input_merged/).join)

      expect(described_class.new(path, killed: [10]).to_s).to start_with(<<~TEXT)
        a queued message was taken once: started, merged or withdrawn: no turn took it (session 5c7fd0b3)
            1970-01-01T00:00:00.000Z pid=10 turn_enqueued enqueued_id=m4
        The end of the log:
        1970-01-01T00:00:00.000Z INFO  worker pid=10 sid=5c7fd0b3 start
      TEXT
    end
  end
end
