# frozen_string_literal: true

require "samagotchi/testing/rspec"

# The source-links bundle's links and refs on a finished answer, through the
# bundle test kit's after_turn hook (chi's event[:present] and event[:refs]),
# its warnings and where a bare URL ends. The note after the turn is
# after_turn_spec.rb's.
RSpec.describe "The source-links bundle on an answer", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:settings) do
    {
      "sources" => [
        { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }
      ]
    }
  end
  # Loaded at the first use, so an example may change +settings+ before it.
  let(:bundle) { load_bundle(bundle_dir, settings: settings) }

  # What the hook notified, with the keys it gave only.
  def notices = bundle.notices.map { |notice| notice.to_h.compact }

  # The refs and the display an answer gets.
  def answered(content, **fields) = bundle.after_turn([user("q"), model(content).merge(fields)])

  def model(content) = { role: "model", content: content }
  def user(content) = { role: "user", content: content }

  # The debug log's lines about +event+.
  def logged(event) = Dir.glob(File.join(sandbox.root, "**", "*.log")).flat_map { |file| File.readlines(file) }.grep(/\b#{event}\b/)

  # The web's links on the note line end the same way.
  # These are the URL-ending test cases.
  it "ends a bare URL before trailing punctuation and unbalanced brackets, keeping balanced parentheses" do
    source_links = bundle.namespace.const_get(:SourceLinks, false).allocate
    {
      'see https://x.test/path.,;:!?\'" now' => "https://x.test/path",
      "https://x.test/Foo_(bar)" => "https://x.test/Foo_(bar)",
      "https://x.test/a)." => "https://x.test/a",
      "https://x.test/Foo_(bar))" => "https://x.test/Foo_(bar)",
      "https://x.test/a(" => "https://x.test/a(",
      "https://x.test/a]" => "https://x.test/a",
      "https://x.test/[a]" => "https://x.test/[a]"
    }.each do |text, url|
      spans = source_links.send(:bare_url_spans, text)
      expect(spans.map { |start, finish| text[start...finish] }).to eq([url]), text
    end
  end

  describe "placeholders in the url template" do
    def texts = notices.map { |n| n[:text] }

    it "leaves an unknown {word} and an out-of-range {7} as text and warns once at compile" do
      settings.replace("sources" => [{ "name" => "W", "pattern" => '\bW-(\d+)\b',
                                       "url" => "https://w.test/{match}/{nope}/{7}" }])
      expect { %w[W-1 W-2].each { |ref| answered(ref) } }.to output(/source-links: W: \{nope\}, \{7\}: no such group/).to_stderr
      expect(texts).to eq(["sources: W W-1 → https://w.test/1/{nope}/{7}", "sources: W W-2 → https://w.test/2/{nope}/{7}"])
      expect(logged("source_links_unknown_placeholder").size).to eq(1)
    end

    it "does not link an unresolved ref in the answer either" do
      settings.replace("sources" => [{ "name" => "N", "pattern" => '\bN(?:-(\d+))?!', "url" => "https://n.test/{1}" }])
      expect(answered("N! and N-3!").shown).to eq("N! and [N-3!](https://n.test/3)")
    end
  end

  describe "the ReDoS guard" do
    let(:settings) do
      {
        "sources" => [
          { "name" => "Evil", "pattern" => "(a{0,10}){10}$", "url" => "https://x/{match}" },
          { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }
        ]
      }
    end

    it "skips the timed-out source, still reports the others, and leaves Regexp.timeout alone" do
      before = Regexp.timeout
      expect { answered("DEMO-123 #{"a" * 20_000}") }.to output(/source-links: Evil timed out; skipped/).to_stderr
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123"])
      expect(logged("source_links_timeout")).not_to be_empty
      expect(Regexp.timeout).to eq(before)
    end
  end

  describe "the links in the answer (event[:present])" do
    # The display text (nil: nothing to present).
    def present(content, **fields) = answered(content, **fields).shown

    def demo(ref) = "[#{ref}](https://example.com/browse/#{ref})"

    it "links every occurrence, the note still lists each ref once" do
      expect(present("See DEMO-1, then DEMO-2 and DEMO-1 again.")).to eq("See #{demo("DEMO-1")}, then #{demo("DEMO-2")} and #{demo("DEMO-1")} again.")
      expect(notices.map { |n| n[:text] }.first).to start_with("sources: DEMO DEMO-1 → ")
    end

    it "leaves a ref in a code span, a fenced block (``` or ~~~, closed or not) or a markdown link alone" do
      text = <<~MD
        Plain DEMO-1, `DEMO-2`, ``a `DEMO-3` b``, [DEMO-4](https://x.test/DEMO-4), [fix for DEMO-5](https://ex.test/pull/9).

        ```ruby
        DEMO-6
        ```

        ~~~
        DEMO-7
        ~~~

        After DEMO-8 and https://x.test/DEMO-9 and /browse/DEMO-10.

        ````
        DEMO-11
      MD

      expect(present(text)).to eq(text.sub("Plain DEMO-1", "Plain #{demo("DEMO-1")}").sub("After DEMO-8", "After #{demo("DEMO-8")}"))
      # The note is as before: a ref in code or in another link's label is still named.
      expect(notices.map { |n| n[:text] }.first.scan(/DEMO DEMO-\d+/)).to eq(
        ["DEMO DEMO-1", "DEMO DEMO-2", "DEMO DEMO-3", "DEMO DEMO-5", "DEMO DEMO-6", "DEMO DEMO-7", "DEMO DEMO-8", "DEMO DEMO-11"]
      )
    end

    it "links a ref after a lone backtick (no closing run: not code)" do
      expect(present("a ` DEMO-1")).to eq("a ` #{demo("DEMO-1")}")
    end

    it "leaves the text beyond the 20k scan cap as it is" do
      tail = "#{"x" * 20_000} DEMO-2 end"
      expect(present("DEMO-1 #{tail}")).to eq("#{demo("DEMO-1")} #{tail}")
    end

    it "presents nothing when there is no ref to link" do
      expect(present("nothing here, `DEMO-1` only in code")).to be_nil
    end

    it "builds on an earlier hook's display" do
      expect(present("see DEMO-1", display: "**see** DEMO-1")).to eq("**see** #{demo("DEMO-1")}")
    end

    it "keeps the link target in one piece: spaces and parentheses are percent-encoded" do
      settings.replace("sources" => [{ "name" => "Wiki", "pattern" => "\\bWIKI-(\\d+)\\b", "url" => "https://w.test/Page_(x) {match}" }])
      expect(present("see WIKI-7")).to eq("see [WIKI-7](https://w.test/Page_%28x%29%207)")
    end

    it "links one ref two sources match once, by the first configured" do
      settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
      expect(present("DEMO-1 and ABC-2")).to eq("#{demo("DEMO-1")} and [ABC-2](https://any.test/ABC-2)")
    end

    it "with a timed-out source still links the others" do
      settings["sources"].unshift({ "name" => "Evil", "pattern" => "(a{0,10}){10}$", "url" => "https://x/{match}" })
      tail = "a" * 20_000
      expect(present("DEMO-1 #{tail}")).to eq("#{demo("DEMO-1")} #{tail}")
    end

    it "note: false drops the line and keeps the links" do
      settings["note"] = false
      expect(present("see DEMO-1")).to eq("see #{demo("DEMO-1")}")
      expect(notices).to be_empty
    end

    describe "the note's fallback_for: :display (a UI that renders the links leaves it out)" do
      it "marks the note when the display links every ref it names" do
        present("See DEMO-1, then DEMO-2 and DEMO-1 again.")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "marks it on an earlier hook's display too, when that links every ref" do
        present("see DEMO-1", display: "**see** DEMO-1")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "leaves it unmarked when a ref is only in code (named, not linked)" do
        present("See DEMO-1 and `DEMO-2`.")
        expect(notices.size).to eq(1)
        expect(notices.first).not_to have_key(:fallback_for)
      end

      it "marks it when a ref in code is linked elsewhere in the answer" do
        present("See DEMO-1 and `DEMO-1`.")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "leaves it unmarked when two sources name one ref (the display links the first only)" do
        settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
        present("see DEMO-1")
        expect(notices.first[:text]).to include("https://any.test/DEMO-1")
        expect(notices.first).not_to have_key(:fallback_for)
      end
    end
  end

  describe "the refs on the answer (event[:refs])" do
    # The refs stored (the display text in @display).
    def refs_for(content)
      answer = answered(content)
      @display = answer.shown
      answer.refs
    end

    def demo_ref(key, kind: "issue")
      { match: key, kind: kind, target: { id: key }, label: "DEMO #{key}",
        actions: [{ id: "open", label: "Open in DEMO", url: "https://example.com/browse/#{key}" }] }
    end

    it "adds each linked ref once, an issue with an Open in <source> action; the display is as without refs" do
      expect(refs_for("See DEMO-1, then DEMO-2 and DEMO-1 again.")).to eq([demo_ref("DEMO-1"), demo_ref("DEMO-2")])
      expect(@display)
        .to eq("See [DEMO-1](https://example.com/browse/DEMO-1), then [DEMO-2](https://example.com/browse/DEMO-2) and " \
               "[DEMO-1](https://example.com/browse/DEMO-1) again.")
    end

    it "adds none for a ref it doesn't link (in code, in a link, two sources on one ref: the first)" do
      settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
      expect(refs_for("`DEMO-2` [DEMO-4](https://x.test/DEMO-4) DEMO-1")).to eq([demo_ref("DEMO-1")])
    end

    it "takes a source's kind:" do
      settings["sources"].first["kind"] = "ticket"
      expect(refs_for("DEMO-1")).to eq([demo_ref("DEMO-1", kind: "ticket")])
    end

    %w[File file].each do |bad|
      it "warns and uses issue for a kind: #{bad} (not a short lowercase word, or file)" do
        settings["sources"].first["kind"] = bad
        expect { expect(refs_for("DEMO-1")).to eq([demo_ref("DEMO-1")]) }
          .to output(/source-links: DEMO: kind "#{bad}" is not a short lowercase word/).to_stderr
      end
    end

    it "shortens a long source name's labels (with …) to fit the caps, so its refs aren't refused" do
      name = "N" * 300
      settings.replace("sources" => [{ "name" => name, "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }])
      ref = refs_for("DEMO-1").first

      expect(ref[:actions].first[:label]).to eq("Open in #{"N" * 91}…")
      expect(ref[:actions].first[:label].length).to eq(100)
      expect(ref[:label].length).to eq(200)
      expect(ref[:label]).to end_with("…")
    end

    # chi's limits for refs: it would refuse the ref and log it.
    it "gives chi no ref it would refuse: a URL with userinfo, no host, a bad character or over 2,000 characters" do
      longest = "https://x.test/#{"a" * (2_000 - "https://x.test/R-1".length)}"
      { "https://u:p@x.test/" => [], "https://x.test@evil.test/" => [], "https:///" => [], "https://x.test/^" => [],
        "#{longest}a" => [], longest => ["#{longest}R-1"] }.each do |base, urls|
        answer = load_bundle(bundle_dir, settings: { "sources" => [{ "prefix" => "R", "base_url" => base }] }).after_turn([model("R-1")])
        expect(answer.refs.flat_map { |ref| ref[:actions].map { |action| action[:url] } }).to eq(urls), base
        expect(answer.shown).to start_with("[R-1](")
      end
      expect(logged("refs_rejected")).to eq([])
    end

    it "never makes an action of a URL that isn't http(s): the ref stays a markdown link only" do
      settings.replace("sources" => [{ "name" => "Notes", "prefix" => "NOTE", "base_url" => "javascript:alert('" },
                                     { "name" => "App", "prefix" => "APP", "base_url" => "demo://browse/" },
                                     { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }])
      expect(refs_for("NOTE-1 APP-2 DEMO-3")).to eq([demo_ref("DEMO-3")])
      expect(@display).to eq("[NOTE-1](javascript:alert%28'NOTE-1) [APP-2](demo://browse/APP-2) " \
                             "[DEMO-3](https://example.com/browse/DEMO-3)")
    end
  end
end
