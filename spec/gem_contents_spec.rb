# frozen_string_literal: true

require "bundler"
require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"

# The built gem ships lib/, bin/chi, docs/*.md, README, LICENSE (and
# CHANGELOG.md once it exists): nothing from the dev tree, no directories.
RSpec.describe "The built gem" do
  root = File.expand_path("..", __dir__)
  # Built and listed once, in a process of its own: Ruby 3.3's zlib (3.1)
  # raises Zlib::BufError when a thread interrupt hits a deflate, and this
  # process has threads (ruby/zlib#57, fixed in zlib 3.2.3, Ruby 3.4).
  lister = <<~RUBY
    require "rubygems/package"
    spec = Gem::Specification.load("samagotchi.gemspec")
    path = Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) { Gem::Package.build(spec, true, false, ARGV[0]) }
    puts Gem::Package.new(path).contents
  RUBY

  before(:context) do
    @dir = Dir.mktmpdir("gem-contents")
    @gem = File.join(@dir, "s.gem")
    out, err, status = Open3.capture3(RbConfig.ruby, "-e", lister, @gem, chdir: root)
    raise "building the gem failed: #{err}" unless status.success?

    @files = out.lines(chomp: true)
  end

  after(:context) { FileUtils.rm_rf(@dir) }

  let(:files) { @files }

  it "ships the code, the executable, the docs, README and LICENSE" do
    expect(files).to include("lib/samagotchi.rb", "bin/chi", "README.md", "LICENSE", "docs/configuration.md",
                             "lib/samagotchi/bundles/system/manifest.yml", "lib/samagotchi/web/public/index.html",
                             "lib/samagotchi/bundles/schedules/manifest.yml", "lib/samagotchi/bundles/schedules/scripts/schedules.rb")
    expect(files).to include("CHANGELOG.md") if File.file?(File.join(root, "CHANGELOG.md"))
  end

  it "ships nothing from the dev tree" do
    leaked = files.select do |f|
      f.match?(%r{\A(spec|tmp|pkg|script|node_modules|\.claude)/}) || f == "AGENTS.md" ||
        (f != "lib/.document" && f.split("/").any? { |part| part.start_with?(".") })
    end
    expect(leaked).to eq([])
  end

  # A shipped bundle's own specs (lib/samagotchi/bundles/<name>/spec/) stay
  # in the repo; the test kit they run on ships.
  it "leaves the bundles' own specs out, and ships the bundle test kit" do
    bundle_specs = Dir.glob("lib/samagotchi/bundles/*/spec/**/*", base: root).select { |f| File.file?(File.join(root, f)) }
    expect(bundle_specs).not_to be_empty
    expect(files.grep(%r{\Alib/samagotchi/bundles/[^/]+/spec/})).to eq([])
    kit = Dir.glob("lib/samagotchi/testing{.rb,/*.rb}", base: root)
    expect(kit).to include("lib/samagotchi/testing.rb", "lib/samagotchi/testing/bundle.rb", "lib/samagotchi/testing/rspec.rb",
                           "lib/samagotchi/testing/env_not_shown.rb")
    expect(files).to include(*kit)
  end

  it "ships only files, only under lib/, bin/, docs/ or the top-level docs" do
    expect(files.reject { |f| File.file?(File.join(root, f)) }).to eq([])
    expect(files.reject { |f| f.match?(%r{\A(lib|bin|docs)/}) || %w[README.md LICENSE CHANGELOG.md].include?(f) }).to eq([])
  end

  # rdoc never finishes Engine's many includes, so a docs build that reads lib/
  # hangs. Installed as `gem update` does it (Gem::DependencyInstaller#install):
  # RubyGems then builds the docs twice, and on the second pass rdoc has emptied
  # the spec's rdoc_options. The child ends itself when the docs don't end.
  it "lets `gem update` finish the docs, which RubyGems builds twice there" do
    updater = <<~RUBY
      Thread.new { sleep 20; warn "the docs did not end in 20 s"; exit!(1) }
      require "rubygems/dependency_installer"
      require "rubygems/rdoc"
      Gem.load_plugins
      exit!(3) if Gem.done_installing_hooks.empty?
      Gem::DependencyInstaller.new(document: %w[ri], domain: :local, ignore_dependencies: true).install(ARGV[0])
    RUBY
    home = File.join(@dir, "home")
    # Ruby 4.0 keeps rdoc in Ruby's own gem folder.
    env = { "GEM_HOME" => home, "GEM_PATH" => [home, Gem.default_dir].join(File::PATH_SEPARATOR), "HOME" => home, "GEMRC" => nil }
    out, status = Bundler.with_unbundled_env { Open3.capture2e(env, RbConfig.ruby, "-e", updater, @gem, chdir: @dir) }
    skip "this Ruby's rdoc builds no docs at install (Ruby 3.4's own)" if status.exitstatus == 3
    expect(status).to be_success, out
    expect(out).to include("Parsing documentation for samagotchi-")
    expect(Dir.glob(File.join(home, "doc/samagotchi-*/ri"))).not_to be_empty
    expect(Dir.glob(File.join(home, "doc/samagotchi-*/ri/Samagotchi*"))).to eq([])
  end
end
