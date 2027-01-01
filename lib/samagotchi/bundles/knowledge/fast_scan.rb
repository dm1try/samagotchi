# frozen_string_literal: true

# The knowledge bundle's switch to the optional chi-knowledge-ext gem
# (manifest.yml plugin: parts:), which does Vectors.scan in C. Without the
# gem, Ruby's scan runs. A gem that doesn't load, is of another API or fails
# in a scan never fails a search: Ruby's scan answers and one warning says
# why (docs/internals/knowledge.md, The C scan).
class Plugin
  class FastScan
    # The gem's API this bundle speaks (ChiKnowledgeExt::API).
    API = 1
    FEATURE = "chi_knowledge_ext"
    GEM = "chi-knowledge-ext"

    # What the gem returned isn't the best rows' indexes.
    class BadAnswer < StandardError; end

    # Holding the gem when it is installed and can be used, else nothing.
    def self.load
      return new unless found?

      # Not require's answer: it is false when an earlier load of the bundle
      # brought the gem in.
      raise "it defines no ChiKnowledgeExt" unless defined?(::ChiKnowledgeExt)

      api = ::ChiKnowledgeExt::API
      raise "its API is #{api.inspect}, this chi knows #{API}" unless api == API

      new(::ChiKnowledgeExt, version: ::ChiKnowledgeExt::VERSION.to_s)
    rescue ScriptError, StandardError => e
      warn("knowledge_ext_unusable", e)
      new
    end

    # Requires the gem; false when it isn't installed. RubyGems passes over
    # a gem that isn't compiled for this Ruby as if it were not there (it
    # says so on stderr only, which nobody reads in a worker), so that one is
    # looked up by name.
    def self.found?
      require FEATURE
      true
    rescue LoadError => e
      raise unless e.path == FEATURE
      return false unless defined?(::Gem::Specification) && ::Gem::Specification.find_all_by_name(GEM).any?

      raise "#{GEM} is installed but not compiled for this Ruby: install it again"
    end
    private_class_method :found?

    def self.warn(event, error)
      Samagotchi::Log.warn(:plugins, event, bundle: "knowledge", msg: error.message.lines.first.to_s.chomp)
    end

    # +ext+: what answers scan_hex(hexes, query, keep), nil for none.
    def initialize(ext = nil, version: nil)
      @ext = ext
      @version = version
      @mutex = Mutex.new
    end

    # The held gem's version, nil without one (none, or dropped).
    def version = (@version if @ext)

    # [Vectors.scan's answer, whether the gem gave it]. A gem that fails
    # where Ruby's scan answers is dropped; input Ruby's scan refuses too
    # raises its error, and the gem stays.
    def scan(rows, query, keep:)
      if (ext = @ext)
        begin
          return [chunks(ext, rows, query, keep), true]
        rescue ScriptError, StandardError => e
          failure = e
        end
      end
      best = Vectors.scan(rows, query, keep: keep)
      drop(failure) if failure
      [best, false]
    end

    private

    def chunks(ext, rows, query, keep)
      indexes = ext.scan_hex(rows.map { |row| row["s"] }, query, keep)
      raise BadAnswer, "it returned no list" unless indexes.is_a?(Array)

      size = [keep, rows.size].min
      raise BadAnswer, "it returned #{indexes.size} rows, not #{size}" unless indexes.size == size
      unless indexes.all? { |index| index.is_a?(Integer) && index.between?(0, rows.size - 1) }
        raise BadAnswer, "it returned an index that is no row's"
      end
      raise BadAnswer, "it returned a row twice" if indexes.uniq.size != size

      indexes.map { |index| rows[index]["chunk"] }
    end

    # Once, whichever of two searches at the same time comes first.
    def drop(failure)
      held = @mutex.synchronize { @ext.tap { @ext = nil } }
      self.class.warn("knowledge_ext_failed", failure) if held
    end
  end
end
