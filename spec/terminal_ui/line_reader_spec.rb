# frozen_string_literal: true

require "samagotchi/terminal_ui/line_reader"

RSpec.describe Samagotchi::TerminalUI::LineReader do
  let(:sink) { Queue.new }
  let(:now) { [0.0] }

  # A reader whose reads are +reads+ in order: a line, nil (Ctrl-D), or
  # [error, at] for a read that raises at time +at+.
  def reader(*reads)
    read = lambda do |_prompt, _prefill|
      entry = reads.shift
      next entry unless entry.is_a?(Array)

      error, now[0] = entry
      raise error
    end
    described_class.new(sink, prompt: -> { "> " }, read: read, clock: -> { now.first })
  end

  # What the sink got once the reader ended by itself.
  def items(reader)
    reader.start
    wait_for("the reader to end") { !reader.alive? }
    Array.new(sink.size) { sink.pop }
  ensure
    reader.stop
  end

  it "reads again after a failed read" do
    error = TypeError.new("boom")

    expect(items(reader([error, 1.0], "hello", nil))).to eq([[:read_failed, error], [:line, "hello"], [:line, nil]])
  end

  it "ends when a read fails again within 2 s of the last failure" do
    errors = [TypeError.new("one"), TypeError.new("two"), TypeError.new("three")]

    expect(items(reader([errors[0], 1.0], [errors[1], 3.5], [errors[2], 5.5], "never read")))
      .to eq([[:read_failed, errors[0]], [:read_failed, errors[1]], [:reader_dead, errors[2]]])
  end

  [Errno::EIO, Errno::ENXIO, Errno::ENOTTY, Errno::EBADF].each do |error|
    it "ends without a word once the terminal is gone (#{error})" do
      expect(items(reader([error.new, 1.0]))).to eq([])
    end
  end

  it "ends without a word on an IOError once stdin is closed, not before" do
    error = IOError.new("closed stream")
    expect(items(reader([error, 1.0], nil))).to eq([[:read_failed, error], [:line, nil]])

    allow($stdin).to receive(:closed?).and_return(true)
    expect(items(reader([error, 9.0]))).to eq([])
  end

  it "puts a line back right after its Enter, while Reline still shows it; never over another text" do
    reads = Queue.new
    typed = Queue.new
    reader = described_class.new(sink, prompt: -> { "> " }, read: ->(_prompt, prefill) { reads << prefill; typed.pop })
    shown = "/continue yes"
    allow(reader).to receive(:typed_text) { shown }
    reader.start
    reads.pop(timeout: 2)
    typed << "/continue yes"
    sink.pop(timeout: 2)

    expect(reader.prefill("/continue yes")).to be(false)
    expect(reader.put_back("/continue yes")).to be(true)
    wait_for("the line back in the read", timeout: 2) { reads.pop(timeout: 0.05) == "/continue yes" }
    shown = "typed since"
    expect(reader.put_back("/continue yes")).to be(false)
  ensure
    reader.stop
  end

  it "takes a reprompt and a stop inside a read as before, with no failure told" do
    entered = Queue.new
    held = Queue.new
    blocked = described_class.new(sink, prompt: -> { "> " }, read: ->(_prompt, prefill) { (entered << [prefill]) && held.pop }).start
    pop!(entered, "the first read")
    blocked.reprompt(prefill: "again")

    expect(pop!(entered, "the second read")).to eq(["again"])
    blocked.stop
    expect(blocked).not_to be_alive
    expect(sink).to be_empty
  end
end
