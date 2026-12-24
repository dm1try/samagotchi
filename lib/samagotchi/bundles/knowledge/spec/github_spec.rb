# frozen_string_literal: true

require "fileutils"
require "open3"
require "samagotchi/testing/rspec"

# The knowledge bundle's github sources against a local bare repository
# (a file:// origin), git wrapped to log every spawn's flags and env and
# to read https://github.com/acme/vendor.git as the bare repo (an
# insteadOf of the wrapper's own), gh faked to log and fail (the clone
# and the pull never need it here): never the network. The real sqlite3 CLI
# (SAMAGOTCHI_SKIP_SQLITE=1 skips them where there is none).
RSpec.describe "The knowledge bundle's github sources", :bundle do
  before do
    skip "SAMAGOTCHI_SKIP_SQLITE=1" if ENV["SAMAGOTCHI_SKIP_SQLITE"] == "1"
    FileUtils.mkdir_p(work)
    git(sandbox.root, "init", "-q", "--bare", "-b", "main", bare)
    git(work, "init", "-q", "-b", "main")
    git(work, "remote", "add", "origin", "file://#{bare}")
    commit({ "docs/retry.md" => "# Retry\n\nThe vendor client retries the token refresh three times.\n",
             "lib/client.rb" => "# client\n", "docs/credentials.json" => %({"token": "vendor secret retries"}) }, "init")
    File.symlink("/etc/hosts", File.join(work, "docs", "hosts.md"))
    commit({}, "a symlink")
    # The bare origin is a file:// one, which the bundle's git flags refuse
    # (protocol.allow=never): the spec's git alone allows it, after the log,
    # and reads the GitHub URL as it (the clone's origin stays that URL).
    sandbox.fake_executable("git", %(echo "git TP=$GIT_TERMINAL_PROMPT LFS=$GIT_LFS_SKIP_SMUDGE $*" >> "#{log}"\n) +
                                   %(exec "#{real_git}" -c protocol.file.allow=always ) +
                                   %(-c "url.file://#{bare}.insteadOf=https://github.com/acme/vendor.git" ) +
                                   %(-c "url.file:///nowhere/gone.git.insteadOf=https://github.com/acme/gone.git" "$@"))
    sandbox.fake_executable("gh", %(echo "gh $*" >> "#{log}"\nexit 1\n))
  end

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:real_git) do
    ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }
       .find { |path| File.executable?(path) && !path.start_with?(sandbox.bin_dir) }
  end
  let(:log) { File.join(sandbox.root, "spawns.log") }
  let(:work) { File.join(sandbox.root, "vendor-src") }
  let(:bare) { File.join(sandbox.root, "vendor.git") }
  let(:cwd) { File.join(sandbox.root, "here").tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:bundle) { load_bundle(bundle_dir, settings: { "refresh_budget_ms" => 10_000 }, host: { cwd: cwd, session_id: "s-1" }) }

  def git(dir, *args)
    out, status = Open3.capture2e(real_git, "-C", dir, "-c", "user.name=x", "-c", "user.email=x@x", *args)
    raise "git #{args.join(" ")}: #{out}" unless status.success?

    out
  end

  def commit(files, message = "change")
    files.each do |path, text|
      full = File.join(work, path)
      FileUtils.mkdir_p(File.dirname(full))
      text.nil? ? FileUtils.rm_f(full) : File.write(full, text)
    end
    git(work, "add", "-A")
    git(work, "commit", "-q", "-m", message)
    git(work, "push", "-q", "origin", "HEAD:main")
  end

  def add(location, **) = bundle.tool("knowledge_add", kind: "github", location: location, max_age: "1d", **)
  def search(query) = bundle.tool("knowledge_search", query: query)
  def catalog = bundle.plugin.catalog_for(bundle.ctx, nil)
  def spawns = File.exist?(log) ? File.readlines(log, chomp: true) : []

  def safe(flag) = "#{flag} core.hooksPath=/dev/null #{flag} core.fsmonitor=false #{flag} protocol.allow=never " \
                   "#{flag} protocol.https.allow=always #{flag} protocol.ssh.allow=always #{flag} submodule.recurse=false"

  it "clones it shallow with git, indexes its tracked text files, and points a hit at its GitHub URL" do
    out = add("acme/vendor", why: "the vendor client")
    expect(out).to match(%r{\Aadded vendor-repo \(github acme/vendor, max_age 1d\): 2 items, \d+ chunks, indexed in})

    hit = search("token refresh")
    sha = git(bare, "rev-parse", "main").strip
    expect(hit).to include("[vendor-repo] acme/vendor:docs/retry.md:1 · retry.md · Retry · updated ")
    expect(hit).to include("→ https://github.com/acme/vendor/blob/#{sha}/docs/retry.md#L1")
    expect(search("vendor secret")).not_to include("credentials")
    expect(bundle.tool("knowledge_list")).to include("vendor-repo · github · acme/vendor · max_age 1d · as of just now · " \
                                                     "2 items/2 chunks · skipped 1 secret, 1 symlink · the vendor client")

    clone = spawns.find { |line| line.include?(" clone ") }
    expect(clone).to match(%r{\Agit TP=0 LFS=1 #{safe("-c")} -c credential\.helper= -c credential\.helper=!gh auth git-credential clone --depth 1 --single-branch --no-tags -- https://github\.com/acme/vendor\.git \S+/clones/acme__vendor__\h{8}\.partial\z})
    # No gh subcommand (gh repo clone --no-upstream is gh 2.90+): gh is only git's credential helper.
    expect(spawns.grep(/\Agh |repo clone|--no-upstream/)).to eq([])
    dir = File.join(catalog.dir, "clones", catalog.source("vendor-repo")["clone"])
    expect(git(dir, "remote", "get-url", "origin").strip).to eq("https://github.com/acme/vendor.git")
  end

  it "pulls at a refresh with gh's credential helper, the hooks off, and the ref after --; a removed file leaves" do
    add("acme/vendor@main:docs")
    expect(search("token refresh")).to include("acme/vendor:docs/retry.md:1")
    expect(search("client")).not_to include("lib/client.rb")

    commit({ "docs/retry.md" => nil, "docs/backoff.md" => "# Backoff\n\nExponential backoff replaced the retries.\n" })
    catalog.update { |data| data["sources"].find { |s| s["name"] == "vendor-repo" }["refreshed_at"] = 0 }
    # A search never waits for a github pull: it runs in the background.
    expect(search("backoff").lines.last).to include("vendor-repo refreshing now")
    wait_for("the pull") { catalog.source("vendor-repo")["refreshed_at"].to_i.positive? }

    expect(search("backoff")).to include("acme/vendor:docs/backoff.md:1")
    expect(search("token refresh")).to include("No results")
    fetch = spawns.find { |line| line.include?(" fetch ") }
    expect(fetch).to eq("git TP=0 LFS=1 #{safe("-c")} -C #{catalog.dir}/clones/" \
                        "#{catalog.source("vendor-repo")["clone"]} -c credential.helper= -c credential.helper=!gh auth " \
                        "git-credential fetch --depth 1 --no-tags origin -- main")
    expect(spawns.grep(/ (?:fetch|reset|ls-tree|log) /)).to all(start_with("git TP=0 LFS=1 -c core.hooksPath=/dev/null"))
  end

  it "spawns git with no transport but https and ssh: a file:// remote is refused" do
    out, status = Open3.capture2e(Samagotchi::GitEnv::UNSET, real_git, *bundle.namespace::Plugin::GithubAdapter::GIT.drop(1), "ls-remote", "file://#{bare}")
    expect(status.success?).to be(false)
    expect(out).to include("transport 'file' not allowed")
  end

  it "clones again when the fetch fails" do
    add("acme/vendor")
    dir = File.join(catalog.dir, "clones", catalog.source("vendor-repo")["clone"])
    git(dir, "remote", "set-url", "origin", "file:///nowhere/at/all")
    catalog.update { |data| data["sources"].find { |s| s["name"] == "vendor-repo" }["refreshed_at"] = 0 }
    search("token")
    wait_for("the re-clone") { catalog.source("vendor-repo")["refreshed_at"].to_i.positive? }
    expect(spawns.count { |line| line.include?(" clone ") }).to eq(2)
    expect(catalog.source("vendor-repo")["last_error"]).to be_nil
  end

  it "says which repository failed to clone, with git's fatal line, and leaves no partial clone" do
    expect(add("acme/gone")).to include("indexing failed: Error: git clone acme/gone: fatal: '/nowhere/gone.git' does not appear to be a git repository")
    expect(Dir.glob(File.join(catalog.dir, "clones", "*"))).to eq([])
  end

  it "removes the clone with the source" do
    add("acme/vendor")
    dir = File.join(catalog.dir, "clones", catalog.source("vendor-repo")["clone"])
    expect(File.directory?(dir)).to be(true)
    expect(bundle.tool("knowledge_remove", name: "vendor-repo")).to start_with("removed vendor-repo: 2 items")
    expect(File.exist?(dir)).to be(false)
  end

  it "leaves no clone when the source is removed during a background fetch (H2)" do
    add("acme/vendor")
    dir = File.join(catalog.dir, "clones", catalog.source("vendor-repo")["clone"])
    catalog.update { |data| data["sources"].find { |s| s["name"] == "vendor-repo" }["refreshed_at"] = 0 }
    listed = false
    allow_any_instance_of(bundle.namespace::Plugin::GithubAdapter).to receive(:items).and_wrap_original do |original|
      bundle.tool("knowledge_remove", name: "vendor-repo") # the fetch's rename lands after the remove
      original.call.tap { listed = true }
    end

    search("token refresh")
    wait_for("the clone gone after the fetch") { listed && !File.exist?(dir) }
    expect(catalog.source("vendor-repo")).to be_nil
    expect(bundle.plugin.store_for(catalog).sigs("vendor-repo")).to eq({})
  end

  it "takes the URL form" do
    expect(add("https://github.com/acme/vendor/tree/main/docs")).to start_with("added vendor-repo (github acme/vendor@main:docs,")
  end

  it "refuses every location that isn't a plain OWNER/REPO[@REF][:PATH], before any spawn" do
    {
      "acme/vendor@--upload-pack=x" => "ref \"--upload-pack=x\" isn't",
      "-x/repo" => "\"-x\" isn't a GitHub owner",
      "acme/.." => "\"..\" isn't a GitHub repository name",
      "acme/-repo" => "\"-repo\" isn't a GitHub repository name",
      "acme/vendor:../etc" => "path \"../etc\" isn't a folder inside",
      "acme/vendor:/etc" => "path \"/etc\" isn't a folder inside",
      "acme/vendor@a..b" => "ref \"a..b\" isn't",
      "acme/vendor@bad~ref" => "ref \"bad~ref\" isn't",
      "https://evil.example/acme/vendor" => "isn't OWNER/REPO",
      "acme vendor" => "isn't OWNER/REPO",
      "acme/vendor/extra" => "isn't OWNER/REPO"
    }.each do |location, why|
      expect(add(location)).to start_with("Error: knowledge_add: ").and(include(why)), location
    end
    expect(spawns.grep(/\Agh | clone /)).to eq([])
  end

  it "names the git command and its subcommand in its timeout, not the -c flag" do
    sandbox.fake_executable("git", "sleep 5")
    ns = bundle.namespace::Plugin
    adapter = ns::GithubAdapter.new({ "location" => "acme/vendor" },
                                    dir: File.join(sandbox.root, "clone"),
                                    project: bundle.ctx.project, timeout: 0.1)

    expect { adapter.send(:git, "ls-tree", "-r", "-z", "--full-tree", "HEAD") }
      .to raise_error(ns::GithubAdapter::Error, /git ls-tree took over 0.1 s/)
    expect { adapter.send(:clone!) }
      .to raise_error(ns::GithubAdapter::Error, /git clone took over 0.1 s/)
  end

  it "takes a chi-style guardrail target: its args and a label" do
    targets = bundle.tools["knowledge_add"].targets
    expect(targets.call({ name: "knowledge_add", args: { "kind" => "github", "location" => "acme/vendor" } }))
      .to eq(args: { kind: "github", location: "acme/vendor" }, label: "knowledge: add acme/vendor")
  end
end
