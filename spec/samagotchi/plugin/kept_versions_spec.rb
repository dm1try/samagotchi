# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/kept_versions"

# Hot reload B1: the versions of a bundle's plugin one Engine read, kept in
# memory (Plugin::KeptVersions).
RSpec.describe Samagotchi::Plugin::KeptVersions do
  subject(:versions) { described_class.new }

  let(:source_class) { Samagotchi::Plugin::Source }
  let(:origin) { Samagotchi::Plugin::Origin }

  def source(word) = source_class.of_texts([["plugin.rb", "/work/spikey/plugin.rb", "class Plugin # #{word}\nend\n"]])

  def record(word, kind: :installed)
    src = source(word)
    Samagotchi::Plugin::LoadRecord.new(bundle: "spikey", code_hash: src.code_hash, namespace: Module.new, counts: {},
                                       guard: false, source: src, origin: origin.new(kind: kind))
  end

  def hash_of(word) = source(word).code_hash

  # A load that ran: kept first (S4), then recorded as running.
  def run(word, kind: :folder, versions: self.versions)
    versions.keep("spikey", source(word), origin: origin.new(kind: kind, path: "/work/spikey"))
    versions.ran(record(word, kind: kind))
  end

  it "keeps the version the Engine started on, as the start and the running one" do
    versions.ran(record("v0", kind: :start))
    start = versions.start_version("spikey")
    expect([start.code_hash, start.loaded?, start.at_start, versions.running("spikey")]).to eq([hash_of("v0"), true, true, start])
    expect(start.source.code_hash).to eq(hash_of("v0"))
  end

  it "keeps the same bytes once, and the bytes it keeps are the raw bytes that were read" do
    read = source("a")
    versions.keep("spikey", read, origin: origin.new(kind: :folder, path: "/work/spikey"))
    versions.keep("spikey", source("a"), origin: origin.new(kind: :folder, path: "/elsewhere"))
    expect(versions.list("spikey").size).to eq(1)
    kept = versions.list("spikey").first
    expect(kept.files.first.bytes).to equal(read.files.first.raw)
    expect([kept.loaded?, kept.asked, kept.refused, kept.failure, kept.origin.path]).to eq([false, false, nil, nil, "/work/spikey"])
  end

  it "reads the list and the running hash together" do
    expect(versions.list_and_running("spikey")).to eq([[], nil])
    run("a")
    run("b")

    expect(versions.list_and_running("spikey")).to eq([versions.list("spikey"), hash_of("b")])
  end

  describe "#last_good" do
    before { versions.ran(record("v0", kind: :start)) }

    it "is the nearest earlier version with another hash, skipping refused and failed ones" do
      run("a")
      run("b")
      versions.keep("spikey", source("c"), origin: origin.new(kind: :folder))
      versions.refused("spikey", hash_of("c"), "SyntaxError: plugin.rb:3")
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("a"))

      versions.failed("spikey", hash_of("a"), hook: "plugin.rb (bundle spikey) before_turn hook", error: "RuntimeError: boom")
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("v0"))
    end

    it "goes between the two newest good versions when typed twice" do
      run("a")
      run("b")
      run("a") # --back
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("b"))
      run("b") # --back again
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("a"))
    end

    it "is nil when nothing good ran before" do
      expect(versions.last_good("spikey")).to be_nil
      expect(versions.last_good("other")).to be_nil
    end

    it "keeps a failed mark while the worker runs, also when the version loads again" do
      run("a")
      expect(versions.failed("spikey", hash_of("a"), hook: "h", error: "RuntimeError: x")).to be true
      expect(versions.failed("spikey", hash_of("a"), hook: "h", error: "RuntimeError: y")).to be false
      run("b")
      run("a") # --to a
      expect(versions.running("spikey").failure).to eq(Samagotchi::Plugin::HookFailure.new(hook: "h", error: "RuntimeError: x"))
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("b"))
    end
  end

  describe "#out" do
    it "says nothing runs: the version that left is --back's, keeps its bytes, and the list names none running" do
      versions = described_class.new(keep: 1)
      %w[a b].each { |word| run(word, versions: versions) }
      versions.keep("spikey", source("c"), origin: origin.new(kind: :folder))
      versions.keep("spikey", source("d"), origin: origin.new(kind: :folder))
      versions.asked("spikey", hash_of("d"))

      versions.out("spikey")
      expect(versions.running("spikey")).to be_nil
      expect(versions.list_and_running("spikey").last).to be_nil
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("b"))
      # The cap: --back's version (the one that left) keeps its bytes, of the others the newest one.
      expect(versions.list("spikey").reject(&:dropped?).map(&:code_hash)).to contain_exactly(hash_of("b"), hash_of("d"))
      expect(versions.list("spikey").map(&:asked)).to all(be(false))
      expect(versions.list("spikey").size).to eq(4)
    end

    it "leaves another bundle as it was, and a later run makes a version the running one again" do
      run("a")
      versions.out("other")
      expect(versions.running("spikey").code_hash).to eq(hash_of("a"))
      versions.out("spikey")
      run("a")
      expect(versions.running("spikey").code_hash).to eq(hash_of("a"))
    end
  end

  it "drops a refused version's bytes but keeps its line; one that loaded before keeps its bytes" do
    versions.ran(record("v0", kind: :start))
    versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    versions.refused("spikey", hash_of("bad"), "SyntaxError: plugin.rb:3")
    bad = versions.matching("spikey", hash_of("bad")[0, 8]).first
    expect([bad.refused, bad.files, bad.dropped?, bad.loaded?, bad.asked]).to eq(["SyntaxError: plugin.rb:3", nil, false, false, false])

    versions.refused("spikey", hash_of("v0"), "out of scope")
    expect([versions.start_version("spikey").loaded?, versions.start_version("spikey").refused]).to eq([true, nil])
    expect(versions.start_version("spikey").files).not_to be_nil
  end

  it "has one question open per bundle: a newer one or a switch clears it" do
    versions.ran(record("v0", kind: :start))
    %w[t u].each { |word| versions.keep("spikey", source(word), origin: origin.new(kind: :folder)) }
    versions.asked("spikey", hash_of("t"))
    versions.asked("spikey", hash_of("u"))
    expect(versions.list("spikey").select(&:asked).map(&:code_hash)).to eq([hash_of("u")])
    run("w")
    expect(versions.list("spikey").select(&:asked)).to eq([])
  end

  it "is no longer refused once its bytes are read again, and refused again by its next refusal" do
    versions.ran(record("v0", kind: :start))
    versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    versions.refused("spikey", hash_of("bad"), "SyntaxError")
    again = versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    expect([again.refused, again.files.nil?]).to eq([nil, false])
    versions.refused("spikey", hash_of("bad"), "RuntimeError: still")
    bad = versions.matching("spikey", hash_of("bad")).first
    expect([bad.refused, bad.files]).to eq(["RuntimeError: still", nil])
  end

  it "keeps at most TEXT characters of a refusal's why and a failure's hook and error" do
    versions.ran(record("v0", kind: :start))
    versions.failed("spikey", hash_of("v0"), hook: "h" * 900, error: "e" * 900)
    versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    versions.refused("spikey", hash_of("bad"), "w" * 900)
    failure = versions.start_version("spikey").failure
    expect([failure.hook.size, failure.error.size]).to eq([described_class::TEXT] * 2)
    expect(versions.matching("spikey", hash_of("bad")).first.refused.size).to eq(described_class::TEXT)
  end

  it "keeps the bytes of a version a question is open for" do
    versions.keep("spikey", source("t"), origin: origin.new(kind: :folder))
    versions.asked("spikey", hash_of("t"))
    asked = versions.list("spikey").first
    expect([asked.asked, asked.loaded?, asked.source.code_hash]).to eq([true, false, hash_of("t")])
  end

  it "holds a version that loaded and has a question open, and answers the question when it runs" do
    versions.ran(record("v0", kind: :start))
    run("a")
    run("b")
    versions.keep("spikey", source("a"), origin: origin.new(kind: :folder)) # going back to a asks first
    versions.asked("spikey", hash_of("a"))
    a = versions.matching("spikey", hash_of("a")).first
    expect([a.loaded?, a.asked, a.good?]).to eq([true, true, true])
    expect(versions.last_good("spikey").code_hash).to eq(hash_of("a"))
    versions.ran(record("a"))
    expect(versions.running("spikey").asked).to be false
  end

  it "loads a version again from its kept bytes with the same hash, also with an internal encoding set" do
    text = "class Plugin # caf\u00e9\nend\n".encode("UTF-8")
    internal = Encoding.default_internal
    verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_internal = Encoding::UTF_16LE
    read = source_class.of_texts([["plugin.rb", "/w/plugin.rb", text]])
    versions.keep("spikey", read, origin: origin.new(kind: :folder))
    again = versions.list("spikey").first.source
    expect(again.code_hash).to eq(read.code_hash)
    expect(again.files.first.text.encoding).to eq(Encoding::UTF_16LE)
  ensure
    Encoding.default_internal = internal
    $VERBOSE = verbose
  end

  describe "#matching" do
    before do
      run("a")
      run("b")
    end

    it "finds by the first letters of the hash, in any case" do
      expect(versions.matching("spikey", hash_of("a")[0, 6].upcase).map(&:code_hash)).to eq([hash_of("a")])
    end

    it "finds nothing for a prefix that isn't hex, or an unknown bundle" do
      expect(versions.matching("spikey", "zz")).to eq([])
      expect(versions.matching("spikey", "")).to eq([])
      expect(versions.matching("other", hash_of("a")[0, 6])).to eq([])
    end

    it "finds several for a prefix more than one starts with" do
      first, second = (0..40).map { |n| "x#{n}" }.group_by { |word| hash_of(word)[0] }.values.find { |words| words.size > 1 }
      run(first)
      run(second)
      expect(versions.matching("spikey", hash_of(first)[0]).map(&:code_hash)).to include(hash_of(first), hash_of(second))
    end
  end

  describe "the cap" do
    subject(:versions) { described_class.new(keep: 2) }

    it "never drops the start, the running or the --back version; of the others, the newest keep theirs" do
      versions.ran(record("v0", kind: :start))
      %w[a b c d e f].each { |word| run(word) }
      holders = versions.list("spikey").select(&:files).map(&:code_hash)
      expect(holders).to contain_exactly(hash_of("v0"), hash_of("f"), hash_of("e"), hash_of("d"), hash_of("c"))
      expect(versions.list("spikey").select(&:dropped?).map(&:code_hash)).to contain_exactly(hash_of("a"), hash_of("b"))
      expect(versions.list("spikey").size).to eq(7)
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("e"))
    end

    it "keeps the --back version's bytes after 25 failed trials in a row" do
      versions.ran(record("v0", kind: :start))
      run("good")
      25.times do |n|
        run("bad#{n}")
        versions.failed("spikey", hash_of("bad#{n}"), hook: "h", error: "RuntimeError: #{n}")
      end
      back = versions.last_good("spikey")
      expect(back.code_hash).to eq(hash_of("good"))
      expect(back.source.code_hash).to eq(hash_of("good"))
      expect(versions.start_version("spikey").files).not_to be_nil
      expect(versions.running("spikey").files).not_to be_nil
      expect(versions.list("spikey").count(&:files)).to eq(5)
    end

    it "skips a dropped version for --back" do
      versions.ran(record("v0", kind: :start))
      %w[a b c d e f].each { |word| run(word) }
      expect(versions.matching("spikey", hash_of("b")).first.dropped?).to be true
      %w[e d c].each { |word| versions.failed("spikey", hash_of(word), hook: "h", error: "x") }
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("v0"))
    end

    it "forgets the versions holding no bytes past the newest listed ones, never the start, running or --back one" do
      versions = described_class.new(keep: 2, listed: 3)
      versions.ran(record("v0", kind: :start))
      versions.keep("spikey", source("good"), origin: origin.new(kind: :folder))
      versions.ran(record("good", kind: :folder))
      %w[a b c d e f g].each do |word|
        versions.keep("spikey", source(word), origin: origin.new(kind: :folder))
        versions.ran(record(word, kind: :folder))
        versions.failed("spikey", hash_of(word), hook: "h", error: "x")
      end
      versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
      versions.refused("spikey", hash_of("bad"), "SyntaxError")
      listed = versions.list("spikey")
      expect(listed.map(&:code_hash)).to match_array(%w[v0 good g f e d bad].map { |word| hash_of(word) })
      expect(listed.reject(&:files).map(&:code_hash)).to contain_exactly(hash_of("e"), hash_of("d"), hash_of("bad"))
      expect(versions.matching("spikey", hash_of("c")) + versions.matching("spikey", hash_of("a"))).to be_empty
      expect(versions.last_good("spikey").code_hash).to eq(hash_of("good"))
    end

    it "holds the bytes again when a dropped version is read again" do
      versions.ran(record("v0", kind: :start))
      %w[a b c d e].each { |word| run(word) }
      run("a")
      expect(versions.running("spikey").files).not_to be_nil
    end
  end

  it "lists the loaded versions by their last run, then the others" do
    versions.ran(record("v0", kind: :start))
    run("a")
    versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    versions.refused("spikey", hash_of("bad"), "SyntaxError")
    versions.keep("spikey", source("v0"), origin: origin.new(kind: :folder)) # read again, not run
    expect(versions.list("spikey").map(&:code_hash)).to eq([hash_of("a"), hash_of("v0"), hash_of("bad")])
  end

  it "builds a kept version again under the path it was read from" do
    versions.keep("spikey", source_class.of_texts([["plugin.rb", "/work/spikey/plugin.rb", "raise 'kept boom'\n"]]),
                  origin: origin.new(kind: :folder, path: "/work/spikey"))
    kept = versions.list("spikey").first.source
    loader = Samagotchi::Plugin::Loader
    namespace = loader.fresh_namespace("spikey")
    expect { loader.build("spikey", kept, Samagotchi::Plugin::Registries.new, settings: {}, namespace: namespace) }
      .to raise_error(RuntimeError, "kept boom") { |error| expect(error.backtrace.first).to start_with("/work/spikey/plugin.rb:1") }
  ensure
    loader.remove_namespace(namespace)
  end

  it "holds only strings and plain data, never a module, a proc or an object of the plugin" do
    versions.ran(record("v0", kind: :start))
    run("a")
    versions.failed("spikey", hash_of("a"), hook: "h", error: "RuntimeError: x")
    versions.keep("spikey", source("bad"), origin: origin.new(kind: :folder))
    versions.refused("spikey", hash_of("bad"), "SyntaxError")

    allowed = [String, Symbol, Integer, Time, NilClass, TrueClass, FalseClass, Array, Hash,
               Samagotchi::Plugin::KeptVersion, Samagotchi::Plugin::KeptFile, Samagotchi::Plugin::Origin,
               Samagotchi::Plugin::HookFailure]
    seen = []
    walk = lambda do |value|
      seen << value.class
      case value
      when Array then value.each(&walk)
      when Hash then value.each { |key, item| walk.call(key) || walk.call(item) }
      when Data then value.to_h.each_value(&walk)
      end
    end
    versions.bundles.each { |bundle| versions.list(bundle).each(&walk) }
    expect(seen.uniq - allowed).to eq([])
    expect(seen).to include(Samagotchi::Plugin::KeptVersion, Samagotchi::Plugin::KeptFile)
  end

  it "takes marks from other threads while it keeps" do
    versions.ran(record("v0", kind: :start))
    threads = Array.new(4) do |n|
      Thread.new do # thread-ok: a spec's concurrent marks, joined below
        25.times { |i| versions.failed("spikey", hash_of("v0"), hook: "h#{n}", error: "e#{i}") }
      end
    end
    10.times { |i| run("t#{i}") }
    threads.each { |thread| join!(thread, "a marking thread") }
    expect(versions.start_version("spikey").failure).not_to be_nil
    expect(versions.list("spikey").size).to eq(11)
  end

  describe "#hold (plan D: an agent's switch waits for its turn's end)" do
    let(:small) { described_class.new(keep: 2, listed: 2) }

    def ask(word, versions = small) = versions.keep("spikey", source(word), origin: origin.new(kind: :folder, path: "/work"))

    it "keeps a held hash's bytes and line through many reads past the cap, until it is released" do
      ask("held")
      small.hold("spikey", hash_of("held"))
      25.times { |n| ask("other#{n}") }

      held = small.matching("spikey", hash_of("held")).first
      expect(held.files).not_to be_nil
      expect(small.held?("spikey", hash_of("held"))).to be true

      small.release("spikey", hash_of("held"))
      expect(small.held?("spikey", hash_of("held"))).to be false
      expect(small.matching("spikey", hash_of("held"))).to eq([])
    end

    it "counts holds: two holds want two releases" do
      ask("held")
      2.times { small.hold("spikey", hash_of("held")) }
      small.release("spikey", hash_of("held"))
      expect(small.held?("spikey", hash_of("held"))).to be true
      small.release("spikey", hash_of("held"))
      expect(small.held?("spikey", hash_of("held"))).to be false
      small.release("spikey", hash_of("held")) # one too many does nothing
    end

    it "leaves a held hash alone when it is refused" do
      ask("held")
      small.hold("spikey", hash_of("held"))
      small.refused("spikey", hash_of("held"), "SyntaxError")
      held = small.matching("spikey", hash_of("held")).first
      expect([held.refused, held.files.nil?]).to eq([nil, false])
    end
  end
end
