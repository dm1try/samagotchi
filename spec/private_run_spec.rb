# frozen_string_literal: true

require "spec_helper"
require "samagotchi/private_run"
require "samagotchi/asker_link"
require "samagotchi/engine"
require "support/test_kernel"

RSpec.describe Samagotchi::PrivateRun do
  it "gives the asker the result delivered in time" do
    run = described_class.new
    worker = Thread.new { run.deliver(:result) } # thread-ok: the worker's side, joined below
    expect(run.wait(5)).to eq(:result)
    join!(worker, "the delivery")
  end

  it "says a delivery after the asker gave up is late, and never shows its result" do
    run = described_class.new
    expect(run.wait(0.01)).to be_nil
    expect(run.deliver(:late)).to be(false)
    expect(run.inspect).to eq("#<Samagotchi::PrivateRun>")
  end

  it "words a timeout in whole seconds, rounded up: it may still finish, a shown-once answer is lost, check first" do
    expect(described_class.timeout_words("/share", 10.0))
      .to eq("/share did not answer within 10 s. It may still finish, but its answer won't come here, and anything " \
             "it would show only once (a link, a token) is lost. Check before you run it again.")
    expect(described_class.timeout_words("/share", 0.05)).to start_with("/share did not answer within 1 s. ")
  end

  it "words a run its worker's exit cut: it may have run, a shown-once answer is lost, check first" do
    expect(described_class.cut_words("/share"))
      .to eq("/share got no answer: the session's worker stopped while it ran. It may have run, and anything " \
             "it would show only once (a link, a token) is lost. Check before you run it again.")
  end
end

RSpec.describe "Engine#spawn_private" do
  let(:engine) { Samagotchi::Engine.new(client: test_client, kernel: test_kernel, profile: "gemma4") }

  before { allow(Samagotchi::Tools::MemoryRead).to receive(:call).and_return("") }

  it "counts up to the limit, out when the block ends and before deliver, unseen by anytime_running?" do
    gate = Queue.new
    delivered = Queue.new
    threads = Array.new(2) { engine.spawn_private(limit: 2, deliver: ->(value) { delivered << value }) { gate.pop } }

    expect(threads).to all(be_a(Thread))
    expect(engine.spawn_private(limit: 2, deliver: ->(_) {}) { raise "must not run" }).to be_nil
    expect(engine.anytime_running?).to be(false)

    gate << :one
    expect(delivered.pop).to eq(:one)
    expect(engine.spawn_private(limit: 2, deliver: ->(value) { delivered << value }) { :three }).to be_a(Thread)
    gate << :two
    expect([delivered.pop, delivered.pop]).to contain_exactly(:two, :three)
  end

  it "is joined by #shutdown, so a restart doesn't cut its write" do
    gate = Queue.new
    done = []
    engine.spawn_private(limit: 4, deliver: ->(value) { done << value }) do
      gate.pop
      :written
    end
    opener = Thread.new { gate << true } # thread-ok: lets the run end while shutdown joins it
    engine.shutdown(join_timeout: 5)
    join!(opener, "the gate")
    expect(done).to eq([:written])
  end
end

RSpec.describe Samagotchi::AskerLink do
  it "reads chi web's facts, rebuilding its public URL, and drops a bad one" do
    link = described_class.from_wire("origin" => "https://chi.example.com", "identity_header" => "X-Email",
                                     "base" => "http://10.0.0.2:4567/", "lan" => true)
    expect([link.public_url.origin, link.public_url.identity_header, link.base, link.facts["lan"]])
      .to eq(["https://chi.example.com", "X-Email", "http://10.0.0.2:4567/", true])
    expect(link.to_wire).to eq(origin: "https://chi.example.com", identity_header: "X-Email", base: "http://10.0.0.2:4567/",
                               lan: true)
    expect(described_class.from_wire("origin" => "http://not-https", "base" => "javascript:x")).to be_nil
    expect(described_class.from_wire(nil)).to be_nil
  end

  it "is per thread: two private runs at once on one Context see their own asker" do
    a = described_class.new(base: "http://a/")
    b = described_class.new(base: "http://b/")
    ready = Queue.new
    go = Queue.new
    seen = {}
    threads = { a => "a", b => "b" }.map do |link, key|
      Thread.new do # thread-ok: two private runs at once, joined below
        described_class.as(link) do
          ready << true
          go.pop
          seen[key] = described_class.current&.base
        end
      end
    end
    2.times { ready.pop }
    2.times { go << true }
    threads.each { |thread| join!(thread, "a private run") }

    expect(seen).to eq("a" => "http://a/", "b" => "http://b/")
    expect(described_class.current).to be_nil
    expect(described_class.current(fallback: -> { a })).to be(a)
  end
end
