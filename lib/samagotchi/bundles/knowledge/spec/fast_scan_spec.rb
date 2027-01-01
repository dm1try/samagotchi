# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "samagotchi/testing/rspec"
require_relative "support/stand_in_ext"

# The switch between Ruby's scan and the chi-knowledge-ext gem's (FastScan),
# on stand-ins for the gem: none of this needs the real one, or minds it.
RSpec.describe "The knowledge bundle's fast scan", :bundle do
  include StandInExt

  let(:bundle_dir) { File.expand_path("..", __dir__) }
  let(:ns) { load_bundle(bundle_dir).namespace::Plugin }
  let(:rows) do
    [[3, 1], [100, 2], [-7, 90], [50, 60], [0, 0]].each_with_index.map do |bytes, index|
      { "chunk" => 11 + index, "s" => bytes.pack("c*").unpack1("H*").upcase }
    end
  end
  let(:query) { [0.25, 0.5] }

  after { remove_stand_in_ext }

  def warned(event) = sandbox.log_records(event).select { |record| record.level == "WARN" }.map(&:fields)

  def warnings = sandbox.log_records.select { |record| record.level == "WARN" }

  def load_with(source)
    stand_in_ext(source)
    ns::FastScan.load
  end

  # What FastScan.load does in a Ruby of its own (no Bundler): its warnings,
  # its version and a scan.
  def load_in_ruby(*options, **env)
    script = <<~RUBY
      module Samagotchi; module Log; def self.warn(_tag, event, msg:, **) = puts("warned \#{event}: \#{msg}"); end; end
      load ARGV[0]
      load ARGV[1]
      fast = Plugin::FastScan.load
      p fast.version, fast.scan([{ "chunk" => 7, "s" => "01" }], [1.0], keep: 1)
    RUBY
    clean = { "RUBYOPT" => nil, "RUBYLIB" => nil, "BUNDLE_GEMFILE" => nil, "BUNDLER_SETUP" => nil, **env }
    out, err, status = Open3.capture3(clean, RbConfig.ruby, *options, "-e", script,
                                      File.join(bundle_dir, "vectors.rb"), File.join(bundle_dir, "fast_scan.rb"))
    expect(status).to be_success, err
    out
  end

  def ruby_scan(keep: 3) = ns::Vectors.scan(rows, query, keep: keep)

  describe ".load" do
    it "takes a gem of API 1, with its version" do
      fast = load_with(StandInExt::GOOD)
      expect(fast.version).to eq("0.1.0")
      expect(warnings).to eq([])
    end

    it "takes it again when it was loaded before (a bundle's reload: require answers false)" do
      load_with(StandInExt::GOOD)
      expect(ns::FastScan.load.version).to eq("0.1.0")
    end

    it "holds nothing and says nothing when the gem isn't installed" do
      fast = load_with(StandInExt::ABSENT)
      expect(fast.version).to be_nil
      expect(fast.scan(rows, query, keep: 3)).to eq([ruby_scan, false])
      expect(warnings).to eq([])
    end

    # ABSENT only says what Ruby's LoadError looks like; here it is Ruby's own.
    it "says nothing in a Ruby with no gems at all" do
      expect(load_in_ruby("--disable-gems")).to eq("nil\n[[7], false]\n")
    end

    it "warns of a gem that is installed but not compiled, which RubyGems passes over as if it were not there" do
      gem_home = File.join(sandbox.root, "gems")
      lib = File.join(gem_home, "gems", "chi-knowledge-ext-0.1.0", "lib")
      FileUtils.mkdir_p([lib, File.join(gem_home, "specifications")])
      File.write(File.join(lib, "chi_knowledge_ext.rb"), StandInExt::GOOD)
      File.write(File.join(gem_home, "specifications", "chi-knowledge-ext-0.1.0.gemspec"), <<~RUBY)
        # -*- encoding: utf-8 -*-
        # stub: chi-knowledge-ext 0.1.0 ruby lib
        # stub: ext/chi_knowledge_ext/extconf.rb

        Gem::Specification.new do |s|
          s.name = "chi-knowledge-ext"
          s.version = "0.1.0"
          s.summary = "a stand-in"
          s.authors = ["nobody"]
          s.require_paths = ["lib"]
          s.extensions = ["ext/chi_knowledge_ext/extconf.rb"]
        end
      RUBY
      expect(load_in_ruby("GEM_HOME" => gem_home, "GEM_PATH" => gem_home))
        .to eq("warned knowledge_ext_unusable: chi-knowledge-ext is installed but not compiled for this Ruby: " \
               "install it again\nnil\n[[7], false]\n")
    end

    {
      "of another API" => ["module ChiKnowledgeExt; VERSION = '9.0.0'; API = 2; end", "its API is 2, this chi knows 1"],
      "with no API" => ["module ChiKnowledgeExt; VERSION = '0.0.1'; end", "API"],
      "with no VERSION" => ["module ChiKnowledgeExt; API = 1; end", "VERSION"],
      "that defines no ChiKnowledgeExt" => ["", "it defines no ChiKnowledgeExt"],
      "whose compiled file is missing" => ['require "chi_knowledge_ext/no_such_file"', "chi_knowledge_ext/no_such_file"],
      "that raises a LoadError with no path" => ['raise LoadError, "wrong architecture"', "wrong architecture"],
      "that raises a ScriptError" => ['raise NotImplementedError, "not on this machine"', "not on this machine"],
      "that doesn't parse" => ["module ChiKnowledgeExt; def", "chi_knowledge_ext.rb"],
      "that raises a StandardError" => ['raise "broken build"', "broken build"],
      "that raises after it defined everything" => ["#{StandInExt::GOOD}\nraise 'too late'", "too late"]
    }.each do |what, (source, why)|
      it "leaves a gem #{what}, with one warning" do
        fast = load_with(source)
        expect(fast.version).to be_nil
        expect(fast.scan(rows, query, keep: 3)).to eq([ruby_scan, false])
        expect(warnings.size).to eq(1)
        expect(warned("knowledge_ext_unusable")).to match([include("bundle" => "knowledge", "msg" => include(why))])
      end
    end
  end

  describe "#scan" do
    it "answers Ruby's chunks through the gem, for a keep under, at and over the row count, and for no rows" do
      fast = load_with(StandInExt::GOOD)
      [0, 1, 3, 5, 100].each { |keep| expect(fast.scan(rows, query, keep: keep)).to eq([ruby_scan(keep: keep), true]) }
      expect(fast.scan([], query, keep: 3)).to eq([[], true])
      expect(ChiKnowledgeExt::CALLS).to eq([5, 5, 5, 5, 5, 0])
      expect(warnings).to eq([])
    end

    {
      "raises a StandardError" => ['raise "lost"', "lost"],
      "raises a ScriptError" => ['raise NotImplementedError, "no scan"', "no scan"],
      "refuses rows Ruby reads" => ['raise TypeError, "a row is odd"', "a row is odd"],
      "returns nil" => ["nil", "it returned no list"],
      "returns a String" => ['"012"', "it returned no list"],
      "returns an index past the last row" => ["[0, 1, 5]", "it returned an index that is no row's"],
      "returns a negative index" => ["[0, 1, -1]", "it returned an index that is no row's"],
      "returns an index that is no Integer" => ["[0, 1, 2.0]", "it returned an index that is no row's"],
      "returns nil for an index" => ["[0, 1, nil]", "it returned an index that is no row's"],
      "returns an index twice" => ["[0, 1, 1]", "it returned a row twice"],
      "returns too few rows" => ["[0, 1]", "it returned 2 rows, not 3"],
      "returns too many rows" => ["[0, 1, 2, 3]", "it returned 4 rows, not 3"],
      "returns nothing" => ["[]", "it returned 0 rows, not 3"]
    }.each do |what, (body, why)|
      it "answers by Ruby's scan when the gem #{what}, warns once and drops the gem" do
        fast = load_with(StandInExt.scanning(body))
        expect(fast.version).to eq("0.1.0")
        2.times { expect(fast.scan(rows, query, keep: 3)).to eq([ruby_scan, false]) }
        expect(fast.version).to be_nil
        expect(ChiKnowledgeExt::CALLS.size).to eq(1)
        expect(warnings.size).to eq(1)
        expect(warned("knowledge_ext_failed")).to match([include("bundle" => "knowledge", "msg" => why)])
      end
    end

    it "raises what Ruby's scan raises for bad input, and keeps the gem" do
      fast = load_with(StandInExt::GOOD)
      { [rows, [Float::NAN, 1.0], 3] => ArgumentError, [rows, query, -1] => ArgumentError,
        [rows, ["a", 1.0], 3] => TypeError, [[{ "chunk" => 1, "s" => 7 }], query, 3] => TypeError }
        .each do |(bad_rows, bad_query, keep), error|
          as_today = begin
            ns::Vectors.scan(bad_rows, bad_query, keep: keep)
          rescue StandardError => e
            e
          end
          expect(as_today).to be_a(error)
          expect { fast.scan(bad_rows, bad_query, keep: keep) }
            .to raise_error(error, as_today.message) { |raised| expect(raised.cause).to be_nil }
        end
      expect(fast.version).to eq("0.1.0")
      expect(fast.scan(rows, query, keep: 3)).to eq([ruby_scan, true])
      expect(warnings).to eq([])
    end

    it "warns once when two searches fail in it at the same time" do
      fast = load_with(StandInExt.scanning('BOTH << 1; 500.times { BOTH.size < 2 && sleep(0.01) }; raise "lost"')
                                  .sub("CALLS = []", "CALLS = []; BOTH = Queue.new"))
      answers = Array.new(2) { Thread.new { fast.scan(rows, query, keep: 3) } }
                     .map { |thread| join!(thread, "a scan", timeout: 20).value }
      expect(answers).to eq([[ruby_scan, false]] * 2)
      expect(warned("knowledge_ext_failed").size).to eq(1)
    end
  end
end
