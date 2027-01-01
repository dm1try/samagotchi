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

  # A Reprompt lands in the reader thread wherever that is by then. Each
  # example holds the reader at one place (a hand-over queue, no sleeps),
  # hands a text over there and lets the reader go on.
  describe "a text handed over with #prefill" do
    let(:places) { Hash.new { |hash, key| hash[key] = Queue.new } }
    let(:go) { Queue.new }
    let(:shown) { Queue.new }
    let(:keys) { Queue.new }
    # Reline's line, which keeps the submitted one until the next read resets it.
    let(:line) { +"" }
    let(:held) { [] }

    let(:reader) do
      described_class.new(sink, prompt: -> { stop_at(:prompt); "> " }, read: method(:read))
    end

    before do
      allow($stdin).to receive(:tty?).and_return(true)
      allow(Reline).to receive(:line_buffer) { line.dup }
      reader.start
      expect(pop!(shown, "the first read")).to eq("")
    end

    after { reader.stop }

    # As Reline's read: the last line until it opens, then the text given.
    def read(_prompt, text, &opened)
      stop_at(:before_open)
      line.replace(text.to_s)
      stop_at(:text_in)
      opened&.call(shown: true)
      shown << line.dup
      loop do
        key = keys.pop
        return line.dup if key == :enter

        line << key
        places[:typed] << true
      end
    end

    def stop_at(place)
      return unless held.delete(place)

      places[place] << true
      go.pop
    end

    # The reader ends its read with Enter and is then held at +place+.
    def enter_and_hold(place)
      held << place
      keys << :enter
      pop!(places[place], "the reader at #{place}")
    end

    def type(text)
      keys << text
      pop!(places[:typed], "the keys")
    end

    def next_shown = pop!(shown, "the next read")

    # Enter on the read that shows the text, then the next one, empty.
    def expect_no_more
      keys << :enter
      expect(next_shown).to eq("")
      expect(shown).to be_empty
    end

    { prompt: "before the read opens", before_open: "once the read has the text, before Reline starts",
      text_in: "once the line has the text, before the read says so" }.each do |place, where|
      it "shows it once when it comes #{where}" do
        type("/unqueue")
        enter_and_hold(place)
        expect(reader.prefill("fix the tests")).to be(true)
        go << true

        expect(next_shown).to eq("fix the tests")
        expect_no_more
      end

      it "keeps it when a reprompt without a text comes #{where}" do
        enter_and_hold(:prompt)
        reader.prefill("fix the tests")
        held << place unless place == :prompt
        go << true
        pop!(places[place], "the reader at #{place}") unless place == :prompt
        reader.reprompt(keep_text: true)
        go << true unless place == :prompt

        text = next_shown
        text = next_shown if text.empty?
        expect(text).to eq("fix the tests")
        # A reprompt of the open read shows its text again, in its place.
        wait_for("the reader to read") { reader.typed_text == "fix the tests" }
      end
    end

    it "shows it once when it comes in the open read, and right after Enter" do
      expect(reader.prefill("one")).to be(true)
      expect(next_shown).to eq("one")

      held << :before_open
      keys << :enter
      expect(pop!(sink, "the line")).to eq([:line, "one"])
      pop!(places[:before_open], "the reader after Enter")
      expect(line).to eq("one")
      expect(reader.typed_text).to be_nil
      expect(reader.prefill("one")).to be(true)
      go << true
      expect(next_shown).to eq("one")
      expect_no_more
    end

    it "shows the newer of two" do
      enter_and_hold(:before_open)
      reader.prefill("older")
      expect(reader.prefill("newer")).to be(true)
      go << true

      expect(next_shown).to eq("newer")
      expect_no_more
    end

    it "takes the newer one when the older one went in just before it landed" do
      enter_and_hold(:prompt)
      reader.prefill("older")
      held << :text_in
      go << true
      pop!(places[:text_in], "the older text in the line")
      reader.prefill("newer")
      go << true

      expect(next_shown).to eq("newer")
      expect_no_more
    end

    it "refuses one over typed text" do
      type("mine")
      expect(reader.prefill("fix the tests")).to be(false)
      keys << :enter
      expect(next_shown).to eq("")
    end

    it "keeps what is typed while it is on its way, and shows it in the read after that" do
      allow(Reline).to receive(:line_buffer).and_wrap_original do
        text = line.dup
        # The key comes right after #prefill saw the empty line.
        type("mine") if text.empty? && Thread.current == RSpec.current_example.metadata[:main]
        text
      end
      RSpec.current_example.metadata[:main] = Thread.current
      expect(reader.prefill("fix the tests")).to be(true)

      expect(next_shown).to eq("mine")
      type(" too")
      keys << :enter
      expect(next_shown).to eq("fix the tests")
      expect_no_more
    end

    it "moves typed text along with a reprompt that keeps it, and drops it for one that doesn't" do
      type("mine")
      reader.reprompt(keep_text: true)
      expect(next_shown).to eq("mine")
      reader.reprompt(prefill: "set aside")
      expect(next_shown).to eq("set aside")
      reader.reprompt
      expect(next_shown).to eq("")
    end

    it "gives up a text it hasn't shown yet with #take_text, once" do
      enter_and_hold(:before_open)
      reader.prefill("fix the tests")
      expect(reader.take_text).to eq("fix the tests")
      reader.reprompt
      go << true

      expect(next_shown).to eq("")
      type("mine")
      expect(reader.take_text).to eq("mine")
    end
  end

  it "keeps a text a read opened without showing (a question's) for the next one" do
    texts = Queue.new
    lines = Queue.new
    shows = [false, true, true]
    reader = described_class.new(sink, prompt: -> { "? " }, prefill: "fix the tests", read: lambda do |_prompt, text, &opened|
      opened&.call(shown: shows.shift)
      texts << [text]
      lines.pop
    end).start
    expect(pop!(texts, "the question's read")).to eq(["fix the tests"])
    lines << "2"
    expect(pop!(texts, "the next read")).to eq(["fix the tests"])
    lines << "go"
    expect(pop!(texts, "the last read")).to eq([nil])
  ensure
    reader.stop
  end

  it "doesn't give a text again that the failed read had" do
    texts = []
    read = lambda do |_prompt, text|
      texts << text
      raise TypeError, "boom" if texts.size == 1
    end
    expect(items(described_class.new(sink, prompt: -> { "> " }, prefill: "bad", read: read, clock: -> { 1.0 })).last).to eq([:line, nil])
    expect(texts).to eq(["bad", nil])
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
