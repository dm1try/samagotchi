# frozen_string_literal: true

require "samagotchi/testing/rspec"
require "digest"
require "fileutils"
require "open3"
require "tmpdir"
require "yaml"

# The source-links bundle on :after_turn, through the bundle test kit: its
# hook announces the source refs (ticket keys and issue links, …) the model's
# answer mentions as one line after the turn. Its links and refs on the answer
# are answer_spec.rb's; :question_asked is source_links_spec.rb's.
RSpec.describe "The source-links bundle", :bundle do
  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:manifest) { YAML.safe_load_file(File.join(bundle_dir, "manifest.yml")) }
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

  # Fire :after_turn with the given messages and return the notices.
  def fire(messages, status: "completed", **fields)
    bundle.fire(:after_turn, status: status, messages: messages, **fields)
    notices
  end

  def model(content) = { role: "model", content: content }
  def user(content) = { role: "user", content: content }

  it "notifies with the refs in first-occurrence order, deduped, with URLs" do
    fire([user("hi"), model("See DEMO-123 and DEMO-10, then DEMO-123 again.")])
    expect(notices).to eq([{ text: "sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123, " \
                                   "DEMO DEMO-10 → https://example.com/browse/DEMO-10",
                             level: :info, hook: "plugin.rb (bundle source-links)" }])
  end

  it "scans only the last model message" do
    fire([model("DEMO-1"), user("and?"), model("nothing here")])
    expect(notices).to be_empty
  end

  it "handles string-keyed messages" do
    fire([{ "role" => "model", "content" => "DEMO-7" }])
    expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-7 → https://example.com/browse/DEMO-7"])
  end

  it "does not notify on a canceled turn" do
    fire([model("DEMO-123")], status: "canceled")
    expect(notices).to be_empty
  end

  it "does not notify when the turn ends with a turn_note and no model answer" do
    fire([user("hi"), { role: "system", content: "…", kind: "turn_note" }])
    expect(notices).to be_empty
  end

  it "does not notify when there is no model message at all" do
    fire([user("hi")])
    expect(notices).to be_empty
  end

  it "is a silent no-op with no sources configured" do
    settings.replace({})
    fire([model("DEMO-123")])
    expect(notices).to be_empty
  end

  describe "the pattern form" do
    let(:settings) do
      {
        "sources" => [
          { "name" => "Example", "pattern" => '\bEX-(\d+)\b', "url" => "https://example.com/org/repo/issues/{match}" }
        ]
      }
    end

    it "uses the first capture group for {match}" do
      fire([model("fixed in EX-42")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: Example EX-42 → https://example.com/org/repo/issues/42"])
    end

    it "uses the full match when the pattern has no group" do
      settings.replace("sources" => [{ "name" => "Wiki", "pattern" => "WIKI-\\d+", "url" => "https://wiki/{match}" }])
      fire([model("see WIKI-9")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: Wiki WIKI-9 → https://wiki/WIKI-9"])
    end

    it "honours case_insensitive" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => "ex-(\\d+)", "url" => "https://x/{match}",
                                       "case_insensitive" => true }])
      fire([model("see EX-5")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: EX EX-5 → https://x/5"])
    end

    it "is case-sensitive by default" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => "ex-(\\d+)", "url" => "https://x/{match}" }])
      fire([model("see EX-5")])
      expect(notices).to be_empty
    end
  end

  describe "the URL-skip rule" do
    it "skips a ref inside a bare URL and links one after a space" do
      fire([model("https://x.com/DEMO-123 and see https://x.com DEMO-10")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-10 → https://example.com/browse/DEMO-10"])
    end

    it "stops a bare URL at an unbalanced closing paren" do
      fire([model("(https://x.com/a)DEMO-4")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-4 → https://example.com/browse/DEMO-4"])
    end

    it "keeps a balanced paren inside a bare URL" do
      fire([model("see https://en.wikipedia.org/wiki/DEMO-8_(bar) and DEMO-9")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-9 → https://example.com/browse/DEMO-9"])
    end

    it "skips a ref in a markdown link's label when the target names the same ref" do
      fire([model("[DEMO-123](https://x.com/DEMO-123) plus DEMO-10")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-10 → https://example.com/browse/DEMO-10"])
    end

    it "links a ref in a markdown link's label when the target is something else" do
      fire([model("[fix for DEMO-123](https://example.com/o/r/pull/9)")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123"])
    end

    it "announces a label ref when the target names a different ref (DEMO-1 vs DEMO-12)" do
      fire([model("[DEMO-1](https://example.com/browse/DEMO-12)")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-1 → https://example.com/browse/DEMO-1"])
    end

    it "skips a label ref whose target names it in another case, for a case_insensitive source" do
      settings.replace("sources" => [{ "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/",
                                       "case_insensitive" => true }])
      fire([model("[demo-123](https://x.com/DEMO-123) plus DEMO-10")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-10 → https://example.com/browse/DEMO-10"])
    end

    it "keeps the label ref when only the case matches the target, for a case-sensitive pattern" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => "ex-(\\d+)", "url" => "https://x/{1}" }])
      fire([model("[ex-5](https://x.com/EX-5)")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: EX ex-5 → https://x/5"])
    end

    it "skips a ref in a markdown link's target" do
      fire([model("[the fix](https://x.com/DEMO-123)")])
      expect(notices).to be_empty
    end

    it "skips a ref in a query string" do
      fire([model("?key=DEMO-123")])
      expect(notices).to be_empty
    end

    it "skips a ref in a relative path" do
      fire([model("/browse/DEMO-123")])
      expect(notices).to be_empty
    end

    it "skips a ref followed by a slash" do
      fire([model("DEMO-123/foo")])
      expect(notices).to be_empty
    end

    it "links a ref after a colon or a hash (plain-text ticket shapes)" do
      fire([model("Ticket:DEMO-5 and #DEMO-6")])
      expect(notices.map { |n| n[:text] }).to eq(
        ["sources: DEMO DEMO-5 → https://example.com/browse/DEMO-5, " \
         "DEMO DEMO-6 → https://example.com/browse/DEMO-6"]
      )
    end
  end

  describe "ordering and dedupe" do
    let(:settings) do
      {
        "sources" => [
          { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" },
          { "name" => "Example", "pattern" => '\bEX-(\d+)\b', "url" => "https://example.com/org/repo/issues/{match}" }
        ]
      }
    end

    it "lists refs in first-occurrence order, not config order" do
      fire([model("EX-1 then DEMO-2")])
      expect(notices.map { |n| n[:text] }).to eq(
        ["sources: Example EX-1 → https://example.com/org/repo/issues/1, " \
         "DEMO DEMO-2 → https://example.com/browse/DEMO-2"]
      )
    end

    it "dedupes case-insensitively" do
      settings.replace("sources" => [{ "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/",
                                       "case_insensitive" => true }])
      fire([model("DEMO-123 and demo-123")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123"])
    end
  end

  describe "placeholders in the url template" do
    def texts = notices.map { |n| n[:text] }

    it "fills numbered groups" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => '\b([a-z]+)/([a-z]+)!(\d+)\b',
                                       "url" => "https://ex.test/{1}/{2}/pull/{3}" }])
      fire([model("see acme/web!7")])
      expect(texts).to eq(["sources: EX acme/web!7 → https://ex.test/acme/web/pull/7"])
    end

    it "fills named groups" do
      settings.replace("sources" => [{ "name" => "T", "pattern" => '\b(?<proj>[A-Z]+)~(?<num>\d+)\b',
                                       "url" => "https://t.test/{proj}/{num}" }])
      fire([model("see ABC~12")])
      expect(texts).to eq(["sources: T ABC~12 → https://t.test/ABC/12"])
    end

    it "skips a ref whose numbered or named group did not take part" do
      settings.replace("sources" => [
        { "name" => "N", "pattern" => '\bN(?:-(\d+))?!', "url" => "https://n.test/{1}" },
        { "name" => "M", "pattern" => '\bM(?:-(?<id>\d+))?!', "url" => "https://m.test/{id}" }
      ])
      fire([model("N! and M! but N-3! and M-4!")])
      expect(texts).to eq(["sources: N N-3! → https://n.test/3, M M-4! → https://m.test/4"])
    end

    it "keeps the slashes of {repo} from a named group and escapes each segment" do
      settings.replace("sources" => [{ "name" => "GL", "pattern" => '\b(?<repo>[\w/ ]+\w)!(?<num>\d+)\b',
                                       "url" => "https://gl.test/{repo}/-/merge_requests/{num}" }])
      fire([model("group/sub/my proj!5")])
      expect(texts).to eq(["sources: GL group/sub/my proj!5 → https://gl.test/group/sub/my%20proj/-/merge_requests/5"])
    end

    it "escapes / in {match} and other names" do
      settings.replace("sources" => [{ "name" => "W", "pattern" => '\bW:(?<page>[a-z/]+)', "url" => "https://w.test/{page}" }])
      fire([model("W:a/b")])
      expect(texts).to eq(["sources: W W:a/b → https://w.test/a%2Fb"])
    end

    it "skips a {repo} with an empty, . or .. segment" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => '(?<repo>[\w./]+)#(?<num>\d+)',
                                       "url" => "https://ex.test/{repo}/issues/{num}" }])
      fire([model("../x#6 a//b#7 ./c#8 ok/repo#9")])
      expect(texts).to eq(["sources: EX ok/repo#9 → https://ex.test/ok/repo/issues/9"])
    end

    it "{match} is the first named group when the pattern has named groups, else the whole ref" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => '(?:(?<repo>[a-z]+/[a-z]+))?#(?<num>\d+)',
                                       "url" => "https://ex.test/{match}" }])
      fire([model("o/r#1 and #2")])
      expect(texts).to eq(["sources: EX o/r#1 → https://ex.test/o%2Fr, EX #2 → https://ex.test/%232"])
    end

    it "lists one URL once: two refs to the same URL, the first wins" do
      settings.replace("sources" => [{ "name" => "EX", "pattern" => '(?:(?<repo>[a-z]+/[a-z]+))?#(?<num>\d+)',
                                       "url" => "https://ex.test/o/r/issues/{num}" }])
      fire([model("#12 is o/r#12, and x/y#12 too")])
      expect(texts).to eq(["sources: EX #12 → https://ex.test/o/r/issues/12"])
    end

    it "lets another source link a ref the first one left unlinked" do
      settings.replace("sources" => [
        { "name" => "Opt", "pattern" => '\bX(?:-(\d+))?\b', "url" => "https://opt.test/{1}" },
        { "name" => "Any", "pattern" => '\bX\b', "url" => "https://any.test/{match}" }
      ])
      fire([model("just X")])
      expect(texts).to eq(["sources: Any X → https://any.test/X"])
    end
  end

  describe "parsing a git remote URL" do
    def parse(url)
      bundle.namespace::SourceLinks.parse_remote_url(url)
    end

    {
      "https://user:pw@example.com:8443/o/r.git" => { host: "example.com", repo: "o/r" },
      "http://git.example.com/o/r" => { host: "git.example.com", repo: "o/r" },
      "ssh://git@example.com:22/o/r.git/" => { host: "example.com", repo: "o/r" },
      "git://example.com/o/r.git" => { host: "example.com", repo: "o/r" },
      "git@example.com:o/r.git" => { host: "example.com", repo: "o/r" },
      "ex:o/r" => { host: "ex", repo: "o/r" },
      "git@example-work:o/r" => { host: "example-work", repo: "o/r" },
      "https://example.com/group/sub/proj.git" => { host: "example.com", repo: "group/sub/proj" },
      "/srv/git/r.git" => nil,
      "./r" => nil,
      "../r" => nil,
      "file:///srv/git/r.git" => nil,
      "https://example.com/" => nil,
      "https://example.com/a/../b" => nil,
      "git@example.com:a/./b.git" => nil,
      "" => nil
    }.each do |url, expected|
      it "#{url.inspect} → #{expected.inspect}" do
        expect(parse(url)).to eq(expected)
      end
    end
  end

  describe "{repo} and {host} from the project's git remote" do
    let(:example_pattern) { '(?<![\w/&])(?:(?<repo>[A-Za-z0-9][\w-]*/[\w.-]*\w))?#(?<num>\d+)\b' }
    let(:example) { { "name" => "Example", "pattern" => example_pattern, "url" => "https://example.com/{repo}/issues/{num}" } }
    let(:settings) { { "sources" => [example] } }
    let(:tmp) { Dir.mktmpdir("source-links-remote-") }

    # The user's own git config (insteadOf rewrites) stays out of it. The kit's
    # sandbox puts ENV back after each example.
    before { ENV.update("GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1") }
    after { FileUtils.rm_rf(tmp) }

    def git(*args) = system("git", "-C", tmp, *args, out: File::NULL, err: File::NULL) || raise("git #{args.join(" ")} failed")

    def repo_with(remotes)
      git("init", "-q")
      remotes.each { |name, url| git("remote", "add", name, url) }
    end

    def texts = notices.map { |n| n[:text] }

    it "reads the checkout's remote, whatever repo the environment names" do
      repo_with("origin" => "git@example.com:o/r.git")
      other = File.join(tmp, "other")
      system("git", "init", "-q", other, exception: true)
      system("git", "-C", other, "remote", "add", "origin", "git@example.com:x/other.git", exception: true)

      ENV["GIT_COMMON_DIR"] = File.join(other, ".git")
      Dir.chdir(tmp) { fire([model("See #12.")]) }

      expect(texts).to eq(["sources: Example #12 → https://example.com/o/r/issues/12"])
    end

    it "keeps a url rewrite given with git -c around chi" do
      repo_with("origin" => "git@example.com:o/r.git")

      ENV["GIT_CONFIG_PARAMETERS"] = "'url.git@example.com:x/.insteadOf=git@example.com:o/'"
      Dir.chdir(tmp) { fire([model("See #12.")]) }

      expect(texts).to eq(["sources: Example #12 → https://example.com/x/r/issues/12"])
    end

    it "links #12 to the origin's repo, and a qualified ref to its own" do
      repo_with("origin" => "git@example.com:o/r.git")
      Dir.chdir(tmp) { fire([model("See #12 and rails/rails#5.")]) }
      expect(texts).to eq(["sources: Example #12 → https://example.com/o/r/issues/12, " \
                           "Example rails/rails#5 → https://example.com/rails/rails/issues/5"])
    end

    it "fills {repo} and {host} from the remote for a pattern with no repo group" do
      repo_with("origin" => "https://example.com/group/proj.git")
      example["pattern"] = '(?<![\w/&])#(\d+)\b'
      example["url"] = "https://{host}/{repo}/-/issues/{1}"
      Dir.chdir(tmp) { fire([model("#7")]) }
      expect(texts).to eq(["sources: Example #7 → https://example.com/group/proj/-/issues/7"])
    end

    it "reads the remote named by remote:" do
      repo_with("origin" => "git@example.com:me/fork.git", "upstream" => "https://example.com/them/proj.git")
      example["remote"] = "upstream"
      Dir.chdir(tmp) { fire([model("#3")]) }
      expect(texts).to eq(["sources: Example #3 → https://example.com/them/proj/issues/3"])
    end

    it "fills {host} from the remote" do
      repo_with("origin" => "https://example.com/group/sub/proj.git")
      example["url"] = "https://{host}/{repo}/-/issues/{num}"
      Dir.chdir(tmp) { fire([model("#4")]) }
      expect(texts).to eq(["sources: Example #4 → https://example.com/group/sub/proj/-/issues/4"])
    end

    it "does not fill {host} from the remote for a ref that names its own repo" do
      repo_with("origin" => "https://example.com/group/sub/proj.git")
      example["url"] = "https://{host}/{repo}/-/issues/{num}"
      Dir.chdir(tmp) { fire([model("#4 and other/repo#12")]) }
      expect(texts).to eq(["sources: Example #4 → https://example.com/group/sub/proj/-/issues/4"])
    end

    it "fills {host} for such a ref when the remote's host is remote_host:" do
      repo_with("origin" => "https://example.com/group/sub/proj.git")
      example["url"] = "https://{host}/{repo}/-/issues/{num}"
      example["remote_host"] = "example.com"
      Dir.chdir(tmp) { fire([model("other/repo#12")]) }
      expect(texts).to eq(["sources: Example other/repo#12 → https://example.com/other/repo/-/issues/12"])
    end

    it "does not link a remote-derived ref when the remote's host is not remote_host:" do
      repo_with("origin" => "git@example-work:o/r.git")
      example["remote_host"] = "example.com"
      Dir.chdir(tmp) { fire([model("#12 and rails/rails#5")]) }
      expect(texts).to eq(["sources: Example rails/rails#5 → https://example.com/rails/rails/issues/5"])
    end

    it "compares remote_host case-insensitively and takes a list" do
      repo_with("origin" => "git@Example-Work:o/r.git")
      example["remote_host"] = ["example.com", "example-work"]
      Dir.chdir(tmp) { fire([model("#1")]) }
      expect(texts).to eq(["sources: Example #1 → https://example.com/o/r/issues/1"])
    end

    it "never calls git for a qualified ref" do
      expect(Open3).not_to receive(:capture2)
      Dir.chdir(tmp) { fire([model("rails/rails#5")]) }
      expect(texts).to eq(["sources: Example rails/rails#5 → https://example.com/rails/rails/issues/5"])
    end

    it "does not link #12 outside a git repo, and git says nothing on stderr" do
      outside = !system("git", "-C", tmp, "rev-parse", "--git-dir", out: File::NULL, err: File::NULL)
      skip "the tmp dir is inside a git repo" unless outside

      expect do
        Dir.chdir(tmp) { fire([model("#12")]) }
      end.not_to output.to_stderr_from_any_process
      expect(notices).to be_empty
    end

    it "does not link #12 when the named remote is missing" do
      repo_with({})
      Dir.chdir(tmp) { fire([model("#12")]) }
      expect(notices).to be_empty
    end

    it "asks git once per worker, across turns" do
      repo_with("origin" => "git@example.com:o/r.git")
      expect(Open3).to receive(:capture2).once.and_call_original
      Dir.chdir(tmp) do
        fire([model("#1")])
        fire([model("#2 and #3")])
      end
      expect(texts.last).to eq("sources: Example #2 → https://example.com/o/r/issues/2, Example #3 → https://example.com/o/r/issues/3")
    end

    it "remembers no remote too" do
      expect(Open3).to receive(:capture2).once.and_call_original
      Dir.chdir(tmp) do
        fire([model("#1")])
        fire([model("#2")])
      end
      expect(notices).to be_empty
    end

    it "the documented pattern links PR #12, and not PR#12, &#123;, x/#1 or a/b/c#1" do
      repo_with("origin" => "git@example.com:o/r.git")
      Dir.chdir(tmp) { fire([model("PR #12, PR#13, &#123; x/#1 a/b/c#1")]) }
      expect(texts).to eq(["sources: Example #12 → https://example.com/o/r/issues/12"])
    end

    it "never calls git for a DEMO-only config" do
      settings.replace("sources" => [{ "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" },
                                     { "name" => "Wiki", "pattern" => '\bW-(\d+)', "url" => "https://w.test/{match}" }])
      repo_with("origin" => "git@example.com:o/r.git")
      expect(Open3).not_to receive(:capture2)
      Dir.chdir(tmp) { fire([model("DEMO-1 W-2 #3")]) }
      expect(texts).to eq(["sources: DEMO DEMO-1 → https://example.com/browse/DEMO-1, Wiki W-2 → https://w.test/2"])
    end
  end

  describe "URL escaping" do
    it "escapes a free-form capture group in the URL" do
      settings.replace("sources" => [{ "name" => "Wiki", "pattern" => "WIKI-([A-Za-z0-9 /]+)", "url" => "https://wiki/{match}" }])
      fire([model("see WIKI-a b")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: Wiki WIKI-a b → https://wiki/a%20b"])
    end
  end

  describe "the 20k scan cap" do
    it "finds a ref before the cap and misses one after it" do
      fire([model("DEMO-1 #{"x" * 20_000} DEMO-2")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-1 → https://example.com/browse/DEMO-1"])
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

    it "discards a timed-out source's partial matches" do
      # The Evil source matches EVIL-1 early, then times out on the long run:
      # its partial hit must not be reported.
      settings.replace("sources" => [
        { "name" => "Evil", "pattern" => "EVIL-\\d+|(a{0,10}){10}$", "url" => "https://x/{match}" },
        { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }
      ])
      fire([model("EVIL-1 DEMO-123 #{"a" * 20_000}")])
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123"])
    end
  end

  describe "the max cap" do
    let(:settings) do
      {
        "sources" => [{ "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }],
        "max" => 2
      }
    end

    it "caps the line and appends the overflow count" do
      fire([model("DEMO-1 DEMO-2 DEMO-3 DEMO-4")])
      expect(notices.map { |n| n[:text] }).to eq(
        ["sources: DEMO DEMO-1 → https://example.com/browse/DEMO-1, " \
         "DEMO DEMO-2 → https://example.com/browse/DEMO-2, … +2 more"]
      )
    end
  end

  describe "invalid entries" do
    it "skips an entry with neither prefix nor pattern, a bad regex and a non-mapping, without raising" do
      settings.replace("sources" => [
        { "name" => "Empty" },
        { "name" => "Bad", "pattern" => "(" },
        "not a mapping",
        { "name" => "DEMO", "prefix" => "DEMO", "base_url" => "https://example.com/browse/" }
      ])
      expect { fire([model("DEMO-123")]) }.not_to raise_error
      expect(notices.map { |n| n[:text] }).to eq(["sources: DEMO DEMO-123 → https://example.com/browse/DEMO-123"])
    end

    it "is a no-op when every entry is invalid" do
      settings.replace("sources" => [{ "name" => "Empty" }, { "pattern" => "(" }])
      expect { fire([model("DEMO-123")]) }.not_to raise_error
      expect(notices).to be_empty
    end
  end

  describe "the links in the answer (event[:present])" do
    it "does nothing on a chi without event[:present] but the note, unmarked" do
      expect { fire([model("see DEMO-1")]) }.not_to raise_error
      expect(notices.size).to eq(1)
      expect(notices.first).not_to have_key(:fallback_for)
    end

    describe "the note's fallback_for: :display (a UI that renders the links leaves it out)" do
      it "leaves it unmarked when the display rejected the links (present returns the old text)" do
        present = lambda { |&block|
          block.call("see DEMO-1")
          "see DEMO-1"
        }
        fire([user("q"), model("see DEMO-1")], present: present)
        expect(notices.size).to eq(1)
        expect(notices.first).not_to have_key(:fallback_for)
      end

      it "leaves it unmarked when the turn has nothing to present (present returns nil)" do
        fire([model("see DEMO-1")], present: ->(&_block) {})
        expect(notices.size).to eq(1)
        expect(notices.first).not_to have_key(:fallback_for)
      end
    end
  end

  it "has a manifest whose file and plugin checksums match, and no class-file hooks" do
    manifest["files"].each do |file, sha|
      expect(sha).to eq("sha256:#{Digest::SHA256.hexdigest(File.binread(File.join(bundle_dir, file)))}")
    end
    plugin = manifest.fetch("plugin")
    expect(plugin["sha256"]).to eq("sha256:#{Digest::SHA256.hexdigest(File.binread(File.join(bundle_dir, plugin["file"])))}")
    expect(manifest).not_to have_key("hooks")
    expect(Dir.glob(File.join(bundle_dir, "hooks", "*.rb"))).to eq([])
  end
end
