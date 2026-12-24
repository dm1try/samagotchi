# frozen_string_literal: true

require "json"
require "samagotchi/hooks"
require "samagotchi/testing"
require "samagotchi/answer_display"
require "samagotchi/answer_refs"

# The source-links bundle (lib/samagotchi/bundles/source-links) with what its
# own specs can't reach on the bundle test kit: chi's event[:present] and
# event[:refs] (AnswerDisplay, AnswerRefs), its Log, and the URL-end cases it
# shares with chi web (spec/fixtures/url_ends.json). The rest of its
# :after_turn hook is in the bundle's spec/after_turn_spec.rb.
RSpec.describe "The source-links bundle" do
  let(:settings) do
    {
      "sources" => [
        { "name" => "JIRA", "prefix" => "JIRA", "base_url" => "https://myjira.com/browse/" }
      ]
    }
  end
  let(:notices) { [] }
  let(:bundle) { @bundle = Samagotchi::Testing::Bundle.shipped("source-links", settings: settings) }
  let(:registry) do
    registry = bundle.hooks
    raise "the hook did not load" unless bundle.hook_names(:after_turn) == [["source-links", "plugin.rb", 90]]

    registry.runtime = Samagotchi::Hooks::Runtime.new(
      notify: ->(**kw) { notices << kw },
      ask_user: ->(_question) {},
      stop_turn: ->(**) { false }
    )
    registry
  end

  # The shipped plugin through the bundle test kit (Testing::Bundle), its
  # hooks given this spec's runtime, in a sandbox entered before anything
  # else an example sets in ENV (it puts back the ENV it found).
  around { |example| Samagotchi::Testing::Sandbox.with { example.run } }

  after { @bundle&.shutdown }

  # Fire :after_turn with the given messages and return the notices.
  def fire(messages, status: "completed")
    registry.fire(:after_turn, { type: :after_turn, status: status, messages: messages })
    notices
  end

  def model(content) = { role: "model", content: content }
  def user(content) = { role: "user", content: content }

  describe "the shared URL-end cases" do
    it "keeps the source-links URL spans from the shared fixture" do
      registry
      klass = bundle.namespace.const_get(:SourceLinks, false)
      source_links = klass.allocate
      fixture = JSON.parse(File.read(File.expand_path("../../fixtures/url_ends.json", __dir__)))

      fixture.fetch("rows").each do |row|
        text = row.fetch("text")
        spans = source_links.send(:bare_url_spans, text)
        urls = spans.map { |start, finish| text[start...finish] }
        expect(urls).to eq(row.fetch("ruby_url_spans")), text
      end
    end
  end

  describe "placeholders in the url template" do
    def texts = notices.map { |n| n[:text] }

    def warned_events
      events = []
      allow(Samagotchi::Log).to receive(:warn).and_wrap_original do |original, *args, **kw|
        events << [args[1], kw[:echo]]
        original.call(*args, **kw)
      end
      events
    end

    it "leaves an unknown {word} and an out-of-range {7} as text and warns once at compile" do
      events = warned_events
      settings.replace("sources" => [{ "name" => "W", "pattern" => '\bW-(\d+)\b',
                                       "url" => "https://w.test/{match}/{nope}/{7}" }])
      fire([model("W-1")])
      fire([model("W-2")])
      expect(texts).to eq(["sources: W W-1 → https://w.test/1/{nope}/{7}", "sources: W W-2 → https://w.test/2/{nope}/{7}"])
      placeholder_warnings = events.select { |event, _| event == "source_links_unknown_placeholder" }
      expect(placeholder_warnings.size).to eq(1)
      expect(placeholder_warnings.first[1]).to include("{nope}", "{7}", "W")
    end

    it "does not link an unresolved ref in the answer either" do
      settings.replace("sources" => [{ "name" => "N", "pattern" => '\bN(?:-(\d+))?!', "url" => "https://n.test/{1}" }])
      messages = [user("q"), model("N! and N-3!")]
      answer = Samagotchi::AnswerDisplay.new(messages)
      event = { type: :after_turn, status: "completed", messages: messages }
      event[:present] = answer.presenter(event)
      registry.fire(:after_turn, event)
      expect(answer.text).to eq("N! and [N-3!](https://n.test/3)")
    end
  end

  describe "the ReDoS guard" do
    let(:settings) do
      {
        "sources" => [
          { "name" => "Evil", "pattern" => "(a{0,10}){10}$", "url" => "https://x/{match}" },
          { "name" => "JIRA", "prefix" => "JIRA", "base_url" => "https://myjira.com/browse/" }
        ]
      }
    end

    it "skips the timed-out source, still reports the others, and leaves Regexp.timeout alone" do
      before = Regexp.timeout
      warned = []
      allow(Samagotchi::Log).to receive(:warn).and_wrap_original do |original, *args, **kw|
        warned << [args, kw]
        original.call(*args, **kw)
      end
      expect { fire([model("JIRA-123 #{"a" * 20_000}")]) }.not_to raise_error
      expect(notices.map { |n| n[:text] }).to eq(["sources: JIRA JIRA-123 → https://myjira.com/browse/JIRA-123"])
      expect(warned.map { |args, _| args[1] }).to include("source_links_timeout")
      expect(Regexp.timeout).to eq(before)
    end
  end

  describe "the links in the answer (event[:present])" do
    # Fire :after_turn with a presenter, as the Engine does, and return the
    # display text (nil: nothing to present).
    def present(content, display: nil)
      messages = [user("q"), model(content).merge(display ? { display: display } : {})]
      answer = Samagotchi::AnswerDisplay.new(messages)
      event = { type: :after_turn, status: "completed", messages: messages }
      event[:present] = answer.presenter(event)
      registry.fire(:after_turn, event)
      answer.changed? ? answer.text : nil
    end

    def jira(ref) = "[#{ref}](https://myjira.com/browse/#{ref})"

    it "links every occurrence, the note still lists each ref once" do
      expect(present("See JIRA-1, then JIRA-2 and JIRA-1 again.")).to eq("See #{jira("JIRA-1")}, then #{jira("JIRA-2")} and #{jira("JIRA-1")} again.")
      expect(notices.map { |n| n[:text] }.first).to start_with("sources: JIRA JIRA-1 → ")
    end

    it "leaves a ref in a code span, a fenced block (``` or ~~~, closed or not) or a markdown link alone" do
      text = <<~MD
        Plain JIRA-1, `JIRA-2`, ``a `JIRA-3` b``, [JIRA-4](https://x.test/JIRA-4), [fix for JIRA-5](https://gh.test/pull/9).

        ```ruby
        JIRA-6
        ```

        ~~~
        JIRA-7
        ~~~

        After JIRA-8 and https://x.test/JIRA-9 and /browse/JIRA-10.

        ````
        JIRA-11
      MD

      expect(present(text)).to eq(text.sub("Plain JIRA-1", "Plain #{jira("JIRA-1")}").sub("After JIRA-8", "After #{jira("JIRA-8")}"))
      # The note is as before: a ref in code or in another link's label is still named.
      expect(notices.map { |n| n[:text] }.first.scan(/JIRA JIRA-\d+/)).to eq(
        ["JIRA JIRA-1", "JIRA JIRA-2", "JIRA JIRA-3", "JIRA JIRA-5", "JIRA JIRA-6", "JIRA JIRA-7", "JIRA JIRA-8", "JIRA JIRA-11"]
      )
    end

    it "links a ref after a lone backtick (no closing run: not code)" do
      expect(present("a ` JIRA-1")).to eq("a ` #{jira("JIRA-1")}")
    end

    it "leaves the text beyond the 20k scan cap as it is" do
      tail = "#{"x" * 20_000} JIRA-2 end"
      expect(present("JIRA-1 #{tail}")).to eq("#{jira("JIRA-1")} #{tail}")
    end

    it "presents nothing when there is no ref to link" do
      expect(present("nothing here, `JIRA-1` only in code")).to be_nil
    end

    it "builds on an earlier hook's display" do
      expect(present("see JIRA-1", display: "**see** JIRA-1")).to eq("**see** #{jira("JIRA-1")}")
    end

    it "keeps the link target in one piece: spaces and parentheses are percent-encoded" do
      settings.replace("sources" => [{ "name" => "Wiki", "pattern" => "\\bWIKI-(\\d+)\\b", "url" => "https://w.test/Page_(x) {match}" }])
      expect(present("see WIKI-7")).to eq("see [WIKI-7](https://w.test/Page_%28x%29%207)")
    end

    it "links one ref two sources match once, by the first configured" do
      settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
      expect(present("JIRA-1 and ABC-2")).to eq("#{jira("JIRA-1")} and [ABC-2](https://any.test/ABC-2)")
    end

    it "with a timed-out source still links the others" do
      settings["sources"].unshift({ "name" => "Evil", "pattern" => "(a{0,10}){10}$", "url" => "https://x/{match}" })
      tail = "a" * 20_000
      expect(present("JIRA-1 #{tail}")).to eq("#{jira("JIRA-1")} #{tail}")
    end

    it "note: false drops the line and keeps the links" do
      settings["note"] = false
      expect(present("see JIRA-1")).to eq("see #{jira("JIRA-1")}")
      expect(notices).to be_empty
    end

    describe "the note's fallback_for: :display (a UI that renders the links leaves it out)" do
      it "marks the note when the display links every ref it names" do
        present("See JIRA-1, then JIRA-2 and JIRA-1 again.")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "marks it on an earlier hook's display too, when that links every ref" do
        present("see JIRA-1", display: "**see** JIRA-1")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "leaves it unmarked when a ref is only in code (named, not linked)" do
        present("See JIRA-1 and `JIRA-2`.")
        expect(notices.size).to eq(1)
        expect(notices.first).not_to have_key(:fallback_for)
      end

      it "marks it when a ref in code is linked elsewhere in the answer" do
        present("See JIRA-1 and `JIRA-1`.")
        expect(notices.map { |n| n[:fallback_for] }).to eq([:display])
      end

      it "leaves it unmarked when two sources name one ref (the display links the first only)" do
        settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
        present("see JIRA-1")
        expect(notices.first[:text]).to include("https://any.test/JIRA-1")
        expect(notices.first).not_to have_key(:fallback_for)
      end
    end
  end

  describe "the refs on the answer (event[:refs])" do
    # Fire :after_turn with a presenter and a refs adder, as the Engine
    # does; the refs stored (the display text in @display).
    def refs_for(content)
      messages = [user("q"), model(content)]
      event = { type: :after_turn, status: "completed", messages: messages }
      display = Samagotchi::AnswerDisplay.new(messages)
      event[:present] = display.presenter(event)
      refs = Samagotchi::AnswerRefs.new(messages, cwd: Dir.pwd)
      event[:refs] = refs.adder(event)
      registry.fire(:after_turn, event)
      @display = display.text
      refs.to_a
    end

    def jira_ref(key, kind: "issue")
      { match: key, kind: kind, target: { id: key }, label: "JIRA #{key}",
        actions: [{ id: "open", label: "Open in JIRA", url: "https://myjira.com/browse/#{key}" }] }
    end

    it "adds each linked ref once, an issue with an Open in <source> action; the display is as without refs" do
      expect(refs_for("See JIRA-1, then JIRA-2 and JIRA-1 again.")).to eq([jira_ref("JIRA-1"), jira_ref("JIRA-2")])
      expect(@display)
        .to eq("See [JIRA-1](https://myjira.com/browse/JIRA-1), then [JIRA-2](https://myjira.com/browse/JIRA-2) and " \
               "[JIRA-1](https://myjira.com/browse/JIRA-1) again.")
    end

    it "adds none for a ref it doesn't link (in code, in a link, two sources on one ref: the first)" do
      settings["sources"] << { "name" => "Any", "pattern" => "\\b[A-Z]+-\\d+\\b", "url" => "https://any.test/{match}" }
      expect(refs_for("`JIRA-2` [JIRA-4](https://x.test/JIRA-4) JIRA-1")).to eq([jira_ref("JIRA-1")])
    end

    it "takes a source's kind:" do
      settings["sources"].first["kind"] = "ticket"
      expect(refs_for("JIRA-1")).to eq([jira_ref("JIRA-1", kind: "ticket")])
    end

    %w[File file].each do |bad|
      it "warns and uses issue for a kind: #{bad} (not a short lowercase word, or file)" do
        settings["sources"].first["kind"] = bad
        expect { expect(refs_for("JIRA-1")).to eq([jira_ref("JIRA-1")]) }
          .to output(/source-links: JIRA: kind "#{bad}" is not a short lowercase word/).to_stderr
      end
    end

    it "shortens a long source name's labels (with …) to fit the caps, so its refs aren't refused" do
      name = "N" * 300
      settings.replace("sources" => [{ "name" => name, "prefix" => "JIRA", "base_url" => "https://myjira.com/browse/" }])
      ref = refs_for("JIRA-1").first

      expect(ref[:actions].first[:label]).to eq("Open in #{"N" * 91}…")
      expect(ref[:actions].first[:label].length).to eq(Samagotchi::RefAction::MAX_LABEL)
      expect(ref[:label].length).to eq(Samagotchi::Ref::MAX_LABEL)
      expect(ref[:label]).to end_with("…")
    end

    it "never makes an action of a URL that isn't http(s): the ref stays a markdown link only" do
      settings.replace("sources" => [{ "name" => "Notes", "prefix" => "NOTE", "base_url" => "javascript:alert('" },
                                     { "name" => "App", "prefix" => "APP", "base_url" => "jira://browse/" },
                                     { "name" => "JIRA", "prefix" => "JIRA", "base_url" => "https://myjira.com/browse/" }])
      expect(refs_for("NOTE-1 APP-2 JIRA-3")).to eq([jira_ref("JIRA-3")])
      expect(@display).to eq("[NOTE-1](javascript:alert%28'NOTE-1) [APP-2](jira://browse/APP-2) " \
                             "[JIRA-3](https://myjira.com/browse/JIRA-3)")
    end
  end
end
