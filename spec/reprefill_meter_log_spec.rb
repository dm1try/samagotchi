# frozen_string_literal: true

require "tmpdir"
require "samagotchi/reprefill_meter"
require_relative "support/cache_log"

# The two log lines of the meter: what chi changed in what it had sent
# (prompt_changed, before the request) and whose a cache miss is (cache_miss,
# after the answer).
RSpec.describe Samagotchi::ReprefillMeter, "log lines" do
  include CacheLog

  subject(:meter) { described_class.new(clock: -> { now }) }

  let(:tmp) { Dir.mktmpdir("cache-log") }
  let(:host) { Object.new }

  before { log_to(File.join(tmp, "chi.log")) }
  after { FileUtils.remove_entry(tmp) }

  def now = @now || 0.0

  def part(kind, digest, head: "h1", **) = Samagotchi::PromptPart.build(kind: kind, label: "l", chars: 8, digest: digest, head: head, **)

  def tools(*names) = Samagotchi::PromptPart.build(kind: :tools, label: "l", chars: 8, params: { "tools" => names.map { |name| { "name" => name } } })

  def parts(index: "i", tools: %w[read], head: "h1")
    [tools(*tools), part(:base, "b", head: head), part(:indexes, index, ref: "project", head: head)]
  end

  def message(size, letter = "x", **more) = { role: "user", content: letter * size, **more }

  # One request: a build when +parts+ is given, then what goes out.
  def ask(*messages, system: "S" * 100, tools: %w[read], model: "m", client: host, iteration: 1, parts: nil, layers: [], thinking: nil,
          control_tokens: nil)
    if parts
      meter.take_words
      meter.head(parts: parts, layers: layers, thinking: thinking)
    end
    meter.sending(model, client: client, iteration: iteration) do
      Samagotchi::RequestPrefix.chat(messages: [{ role: "system", content: system }, *messages],
                                     tools: tools.map { |name| { function: { name: name } } }, thinking: {}, control_tokens: control_tokens)
    end
  end

  def answer(prompt, cached, model: "m", client: host) = meter.tokens(model, client: client, prompt: prompt, cached: cached)

  it "says what changed, why, and that the miss is chi's: the forget layer added after a long pause" do
    ask(message(1_000), parts: parts)
    answer(344_844, 340_000)
    @now = 11_160.4
    ask(message(1_000), message(10), tools: %w[read forget_outputs], layers: [:forget],
                                     parts: parts(index: "j", tools: %w[read forget_outputs], head: "h2"))
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=tools changed=tools,indexes@project why=layers kept_est=0 prev=344844"])

    answer(346_507, 0)
    expect(cache_lines).to eq(["cache_miss iteration=1 by=chi at=tools changed=tools,indexes@project why=layers prompt=346507 " \
                               "cached=0 prev=344844 kept_est=0 idle_s=11160"])
    expect(meter.last_miss).to include(by: :chi, at: :tools, why: %i[layers], prompt: 346_507, cached: 0).and be_frozen
  end

  it "is quiet on a session's first request, and when a request only adds and the cache is there" do
    ask(message(10), parts: parts)
    answer(50_000, 0)
    ask(message(10), message(10))
    answer(51_000, 50_000)
    expect(cache_lines).to eq([])
    expect(meter.last_miss).to be_nil
  end

  it "says the server's when chi only added" do
    ask(message(10), parts: parts)
    answer(120_000, 100_000)
    @now = 1_260
    ask(message(10), message(10), parts: parts)
    answer(120_500, 0)
    expect(cache_lines).to eq(["cache_miss iteration=1 by=server prompt=120500 cached=0 prev=120000 kept_est=120000 idle_s=1260"])
  end

  describe "a change in the history" do
    let(:thought) { { role: "assistant", content: "a", reasoning_content: "hmm" } }
    let(:bare) { { role: "assistant", content: "a" } }

    it "names dropped thinking, with how far back it goes" do
      ask(message(3_000), thought, message(7_000), parts: parts)
      answer(300_000, 299_000)
      ask(message(3_000), bare, message(7_000), parts: parts)
      line = cache_lines.first
      expect(line).to match(/\Aprompt_changed iteration=1 at=history why=old_thinking kept_est=9\d{4} prev=300000\z/)
      answer(301_000, 88_000)
      expect(cache_lines.first).to match(/\Acache_miss iteration=1 by=chi at=history why=old_thinking prompt=301000 cached=88000 prev=300000 kept_est=9/)
    end

    it "names images the image window left out" do
      picture = { role: "user", content: [{ type: "image_url", image_url: { url: "data:x" } }] }
      ask(message(3_000), picture, message(7_000), parts: parts)
      answer(300_000, 299_000)
      ask(message(3_000), { role: "user", content: [{ type: "text", text: "[image not sent]" }] }, message(7_000))
      expect(cache_lines.first).to start_with("prompt_changed iteration=1 at=history why=old_images kept_est=")
    end

    it "is quiet when little is lost, and a lost cache is then the server's" do
      ask(message(99_000), thought, message(500), parts: parts)
      answer(300_000, 299_000)
      ask(message(99_000), bare, message(500), parts: parts)
      expect(cache_lines).to eq([])
      answer(300_100, 0)
      expect(cache_lines.first).to match(/\Acache_miss iteration=1 by=server at=history why=old_thinking prompt=300100 cached=0 prev=300000 kept_est=29\d{4} idle_s=0\z/)
    end

    it "takes a late edit with a low cache as the server's: chi kept most of it" do
      ask(message(60_000), message(40_000), parts: parts)
      answer(300_000, 299_000)
      ask(message(60_000), message(40_000, "y"))
      answer(300_000, 20_000)
      expect(cache_lines.last).to match(/\Acache_miss iteration=1 by=server at=history prompt=300000 cached=20000 prev=300000 kept_est=18\d{4}/)
    end

    it "is no miss when a forget batch made the prompt small and most of it was cached" do
      ask(message(50_000), message(50_000), parts: parts)
      answer(300_000, 299_000)
      ask(message(50_000), message(10_000, "y"), iteration: 7)
      answer(180_000, 148_000)
      expect(cache_lines.map { |line| line[/\A\w+/] }).to eq(%w[prompt_changed])
    end
  end

  it "says another model or another host's client, both ways, with a miss only when the cache is gone" do
    ask(message(10), parts: parts)
    answer(300_000, 299_000)
    meter.changing(:model)
    ask(message(10), model: "n", parts: parts(head: "h2"))
    answer(300_000, 0, model: "n")
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=model why=model kept_est=0 prev=300000",
                               "cache_miss iteration=1 by=chi at=model why=model prompt=300000 cached=0 prev=300000 kept_est=0 idle_s=0"])
    meter.changing(:model)
    ask(message(10), parts: parts)
    answer(300_000, 299_000)
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=model why=model kept_est=0 prev=300000"])
    ask(message(10), client: Object.new)
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=model kept_est=0 prev=300000"])
  end

  it "names control tokens sent in another form, not the first request that holds some" do
    ask(message(10), parts: parts)
    answer(300_000, 299_000)
    ask(message(10), message(20), control_tokens: :keep)
    answer(300_000, 299_000)
    expect(cache_lines).to eq([])

    ask(message(10), message(20), message(30), control_tokens: :escape)
    answer(300_000, 9_000)
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=control_tokens prev=300000",
                               "cache_miss iteration=1 by=chi at=control_tokens prompt=300000 cached=9000 prev=300000 idle_s=0"])
  end

  describe "a new worker" do
    it "compares its first prompt with the saved one" do
      meter.saved(parts: parts, new_version: true, cached: true)
      ask(message(10), parts: parts(index: "j", head: "h2"))
      answer(210_000, 9_000)
      expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=new_worker,new_version",
                                 "cache_miss iteration=1 by=chi at=system changed=indexes@project why=new_worker,new_version " \
                                 "prompt=210000 cached=9000"])
    end

    it "sees other tools though a chat prompt's text is the same" do
      meter.saved(parts: parts, new_version: false, cached: true)
      ask(message(10), parts: parts(tools: %w[read grep]))
      expect(cache_lines).to eq(["prompt_changed iteration=1 at=tools changed=tools why=new_worker"])
    end

    it "can't say whose a miss is with the same head, or with an older file's parts" do
      older = parts.map { |one| one.with(head: nil, digest: nil) }
      [parts, older].each do |saved|
        fresh = described_class.new
        fresh.saved(parts: saved, new_version: false, cached: true)
        fresh.head(parts: parts(index: saved == older ? "j" : "i"), layers: [], thinking: nil)
        fresh.sending("m", client: host, iteration: 1) { Samagotchi::RequestPrefix.chat(messages: [message(10)], tools: [], thinking: {}) }
        fresh.tokens("m", client: host, prompt: 210_000, cached: 0)
        expect(cache_lines).to eq(["cache_miss iteration=1 by=unknown prompt=210000 cached=0"])
      end
    end

    it "keeps what its own start resets out of the reason, and a switch in it" do
      meter.changing(:plugin)
      meter.saved(parts: parts, new_version: false, cached: true)
      %i[toolkit plugin model].each { |word| meter.changing(word) }
      ask(message(10), parts: parts(index: "j", head: "h2"))
      expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=model,new_worker"])
    end

    it "says nothing of a cold cache in a session that never had a cached count, nor without saved parts" do
      meter.saved(parts: parts, new_version: false, cached: false)
      ask(message(10), parts: parts)
      answer(210_000, 0)
      fresh = described_class.new
      fresh.saved(parts: [], new_version: false, cached: true)
      fresh.sending("m", client: host, iteration: 1) { Samagotchi::RequestPrefix.chat(messages: [message(10)], tools: [], thinking: {}) }
      fresh.tokens("m", client: host, prompt: 210_000, cached: 0)
      expect(cache_lines).to eq([])
    end
  end

  it "writes no miss for a host that never reports a cached count, but the first request after a switch to it" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    ask(message(10), model: "n")
    answer(50_000, 0, model: "n", client: (silent = Object.new))
    expect(cache_lines.map { |line| line[/\A\w+/] }).to eq(%w[prompt_changed cache_miss])

    ask(message(10), model: "n", client: silent)
    answer(50_000, 0, model: "n", client: silent)
    cache_lines
    ask(message(10), message(10), model: "n", client: silent)
    answer(50_000, 0, model: "n", client: silent)
    expect(cache_lines).to eq([])
  end

  it "needs 8,000 tokens and less than half of them cached" do
    ask(message(10), parts: parts)
    answer(7_999, 7_000)
    ask(message(10))
    answer(9_000, 100)
    ask(message(10))
    answer(9_000, 4_500)
    expect(cache_lines).to eq([])
    ask(message(10))
    answer(9_000, 4_499)
    expect(cache_lines.size).to eq(1)
  end

  it "says a change once while its request is asked again, and compares with the last answered one" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    meter.changing(:plugin)
    3.times { ask(message(10), system: "T" * 100, parts: parts(index: "j", head: "h2")) }
    expect(cache_lines).to eq(["prompt_changed iteration=1 at=system changed=indexes@project why=plugin kept_est=1695 prev=50000"])
    answer(50_000, 1_500)
    expect(cache_lines.size).to eq(1)
    ask(message(10), system: "T" * 100, parts: parts(index: "j", head: "h2"))
    expect(cache_lines).to eq([])
  end

  it "keeps a reason through a Stop before sending, and one that comes during a build for the next one" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    meter.changing(:reload)
    meter.take_words
    meter.changing(:plugin)
    meter.head(parts: parts(index: "j", head: "h2"), layers: [], thinking: nil)
    # Stopped here; the next turn finds the prompt built, then sends.
    meter.sending("m", client: host, iteration: 1) { Samagotchi::RequestPrefix.chat(messages: [{ role: "system", content: "T" }], tools: [], thinking: {}) }
    expect(cache_lines.first).to include("why=reload ")
    answer(50_000, 40_000)
    ask(message(10), parts: parts(index: "k", head: "h3"))
    expect(cache_lines.first).to include("why=plugin ")
  end

  it "says the thinking level changed on the native loop (the prompt is built for it)" do
    ask(message(10), parts: parts, thinking: :high)
    answer(50_000, 40_000)
    ask(message(10), system: "T", parts: parts(head: "h2"), thinking: :off)
    expect(cache_lines.first).to include("at=system why=thinking ")
  end

  it "keeps the last request's tokens over a warm-up, whose reset is the re-prefill count's only" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    meter.reset!
    ask(message(10), message(10))
    expect(answer(50_100, 1_000)).to be_nil
    expect(cache_lines).to eq(["cache_miss iteration=1 by=server prompt=50100 cached=1000 prev=50000 kept_est=50000 idle_s=0"])
  end

  it "says nothing for a request it wasn't told of (the native retry with the cache off), and keeps its baseline" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    answer(50_000, 0)
    ask(message(10))
    answer(50_000, 49_000)
    expect(cache_lines).to eq([])
  end

  it "never breaks a request or the re-prefill count when it fails itself" do
    ask(message(10), parts: parts)
    answer(50_000, 40_000)
    meter.sending("m", client: host, iteration: 1) { raise "no prefix" }
    expect(answer(50_000, 10_000)).to eq(40_000)
    ask(message(10))
    allow(Samagotchi::Log).to receive(:info).and_raise("no log")
    expect(answer(50_000, 10_000)).to eq(40_000)
    expect(log_records.map(&:event)).to include("prompt_change_unread", "cache_miss_unread")
  end
end
