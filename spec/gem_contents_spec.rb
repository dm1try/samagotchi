# frozen_string_literal: true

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
    Dir.mktmpdir("gem-contents") do |dir|
      out, err, status = Open3.capture3(RbConfig.ruby, "-e", lister, File.join(dir, "s.gem"), chdir: root)
      raise "building the gem failed: #{err}" unless status.success?

      @files = out.lines(chomp: true)
    end
  end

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
        f.split("/").any? { |part| part.start_with?(".") }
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

  # rdoc never finishes Engine's many includes, so `gem install` would hang at
  # "Parsing documentation".
  it "keeps every lib file out of the docs `gem install` builds" do
    options = Gem::Specification.load(File.join(root, "samagotchi.gemspec")).rdoc_options
    excluded = options.each_cons(2).filter_map { |flag, value| Regexp.new(value) if flag == "--exclude" }
    lib = files.grep(%r{\Alib/})
    expect(lib).to include("lib/samagotchi/engine.rb")
    expect(lib.reject { |f| excluded.any? { |pattern| pattern.match?(f) } }).to eq([])
  end
end
