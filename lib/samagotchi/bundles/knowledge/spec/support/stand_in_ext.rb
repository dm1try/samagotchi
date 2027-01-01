# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# Stand-ins for the chi-knowledge-ext gem: a chi_knowledge_ext.rb first on
# the load path, so the bundle's own `require` runs and finds it, whether or
# not the real gem is installed here. Without the gem is a stand-in too
# (ABSENT): a spec that turns meaning search on and wants Ruby's scan says so.
module StandInExt
  FEATURE = "chi_knowledge_ext"

  # What `require` raises for a gem that isn't installed.
  ABSENT = <<~RUBY
    error = LoadError.new("cannot load such file -- chi_knowledge_ext")
    error.instance_variable_set(:@path, "chi_knowledge_ext")
    raise error
  RUBY

  # A gem of API 1 with +body+ as its scan_hex(hexes, query, keep); CALLS
  # are the row counts it was asked to scan.
  def self.scanning(body)
    <<~RUBY
      module ChiKnowledgeExt
        VERSION = "0.1.0"
        API = 1
        CALLS = []

        def self.scan_hex(hexes, query, keep)
          CALLS << hexes.size
          #{body}
        end
      end
    RUBY
  end

  # A gem that keeps the contract (docs/internals/knowledge.md, The C scan).
  GOOD = scanning(<<~RUBY)
    raise TypeError, "a row is not a String" unless hexes.all?(String)
    raise TypeError, "a query value is not a number" unless query.all?(Numeric)
    raise ArgumentError, "a query value is not finite" unless query.all?(&:finite?)
    raise ArgumentError, "keep is under 0" if keep.negative?

    scores = hexes.map { |hex| [hex].pack("H*").unpack("c*").zip(query).sum(0.0) { |a, b| b ? a * b : 0.0 } }
    scores.each_index.sort_by { |index| [-scores[index], index] }.first(keep)
  RUBY

  # Make +source+ what `require "chi_knowledge_ext"` loads from now on, and
  # the gem one RubyGems doesn't list (the real one may be installed here).
  def stand_in_ext(source)
    forget_ext
    allow(Gem::Specification).to receive(:find_all_by_name).and_call_original
    allow(Gem::Specification).to receive(:find_all_by_name).with("chi-knowledge-ext").and_return([])
    @stand_in_ext_dir ||= Dir.mktmpdir("stand-in-ext").tap { |dir| $LOAD_PATH.unshift(dir) }
    File.write(File.join(@stand_in_ext_dir, "#{FEATURE}.rb"), source)
  end

  # An after hook: the load path and the constants as they were.
  def remove_stand_in_ext
    forget_ext
    return unless @stand_in_ext_dir

    $LOAD_PATH.delete(@stand_in_ext_dir)
    FileUtils.rm_rf(@stand_in_ext_dir)
  end

  def forget_ext
    $LOADED_FEATURES.reject! { |path| path.include?(FEATURE) }
    Object.send(:remove_const, :ChiKnowledgeExt) if Object.const_defined?(:ChiKnowledgeExt, false)
  end
end
