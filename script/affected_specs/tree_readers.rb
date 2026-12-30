# frozen_string_literal: true

module AffectedSpecs
  # Finds the specs that read a whole folder of the repo (or a doc) as text,
  # from their source: no recorded run ties such a spec to the file a change
  # touches, so a Picker RULES entry has to (spec/affected_specs/tree_readers_spec.rb
  # fails for one no rule covers). Line by line, comment lines skipped:
  # - a string literal with "**" under a top folder: "lib/**/*.rb",
  #   "../lib/samagotchi/**/*.rb" (from the spec's folder), "docs/**/*.md",
  #   "spec/**/*_spec.rb", a git grep pathspec;
  # - a File.join(...) with a separate "**" whose first part is a top folder
  #   ("{lib,script,bin,spec}") or a name bound in the file to a repo path
  #   (`lib = File.expand_path("../lib", __dir__)`, `let(:root) { File.expand_path… }`); a name bound to anything
  #   else (a tmp dir) is no repo read;
  # - a one-star glob under the shipped bundles' folder: a literal
  #   "../../lib/samagotchi/bundles/*/manifest.yml", or a join on a name bound
  #   as above, or on SourceNormalizer's or the test kit's SHIPPED_DIR
  #   (`File.join(…::SHIPPED_DIR, "*", "manifest.yml")`), but in a spec that
  #   stubs that constant (its bundles are its own);
  # - a literal naming one doc, "docs/hooks.md", on a line that reads or
  #   joins it.
  # Specs that read the tree another way (a scan script, a child Ruby's
  # $LOADED_FEATURES, Dir.children: class_cycle_spec, sandbox_spec,
  # core_without_web_spec, shipped_profiles_spec) are not found here; their
  # rules stand on their own.
  class TreeReaders
    TOP = %w[lib docs spec script bin].freeze
    BUNDLES = "lib/samagotchi/bundles"
    # A Read: the spec, the folder (or doc) it reads, and the probe: a path
    # under it that a rule's match glob must cover.
    Read = Data.define(:spec, :tree, :probe)

    LITERAL = /"([^"\n]*)"/
    BINDING = /(?:let\(:(\w+)\)\s*\{\s*|\b(@?\w+)\s*=\s*)(?:Pathname\.new\()?File\.expand_path\(\s*"([^"]*)",\s*__dir__\s*\)/
    JOIN_STAR = /(?:File|\w+)\.join\(\s*([^()]*?),\s*"\*\*"\s*,\s*"([^"]*)"/
    JOIN = /\.join\(\s*(?:\w+::)*(@?\w+)((?:\s*,\s*"[^"]*")+)/
    SHIPPED_STUB = /stub_const\(\s*"[\w:]*SHIPPED_DIR"/
    DOC = %r{\A(?:\.\./)*docs/[\w./-]+\.md\z}
    DOC_LINE = /File\.(?:read|expand_path|join)|\.join\(/

    # +root+: the repo; +specs+: repo-relative spec paths.
    def initialize(root:, specs:)
      @root = root
      @specs = specs
    end

    def reads
      @specs.flat_map do |spec|
        text = File.read(File.join(@root, spec))
        next [] unless text.match?(%r{\*|docs/})

        self.class.reads_in(spec, text)
      end
    end

    # The Reads one spec's source makes.
    def self.reads_in(spec, text)
      dir = File.dirname(spec)
      lines = text.lines.reject { |line| line.match?(/\A\s*#/) }
      bound = lines.join.scan(BINDING).to_h { |let, name, rel| [let || name, resolve(dir, rel)] }
      bound["SHIPPED_DIR"] = BUNDLES unless text.match?(SHIPPED_STUB)
      found = lines.flat_map do |line|
        literal_reads(dir, line) + join_reads(dir, line, bound) + bundle_join_reads(line, bound)
      end
      found.compact.uniq.map { |tree, probe| Read.new(spec: spec, tree: tree, probe: probe) }
    end

    def self.literal_reads(dir, line)
      line.scan(LITERAL).flatten.flat_map do |literal|
        if literal.include?("**")
          glob_read(dir, literal)
        elsif literal.include?("*")
          bundles_read(repo_path(dir, literal))
        elsif literal.match?(DOC) && line.match?(DOC_LINE)
          path = repo_path(dir, literal)
          [[path, path]]
        else
          []
        end
      end
    end

    def self.join_reads(dir, line, bound)
      line.scan(JOIN_STAR).flat_map do |parts, tail|
        names = parts.scan(/"[^"]*"|[^,\s]+/)
        first = names.shift
        base = if first.start_with?('"') then repo_path(dir, first.delete('"'))
               elsif bound.key?(first) then bound[first]
               end
        next [] unless base

        joined = [base, *names.map { |name| name.delete('"') }].reject(&:empty?).join("/")
        next [] unless top?(joined)

        expand_braces(joined).map { |prefix| tree_probe(prefix, tail) }
      end
    end

    def self.bundle_join_reads(line, bound)
      line.scan(JOIN).flat_map do |first, rest|
        next [] unless (base = bound[first])

        bundles_read([base, *rest.scan(LITERAL).flatten].reject(&:empty?).join("/"))
      end
    end

    # "lib/samagotchi/bundles/*/manifest.yml" ->
    # ["lib/samagotchi/bundles", "lib/samagotchi/bundles/x/manifest.yml"];
    # nothing for a glob in one bundle: a change there picks its own specs.
    def self.bundles_read(path)
      return [] unless path&.start_with?("#{BUNDLES}/*")

      [[BUNDLES, path.gsub(/\*+/, "x")]]
    end

    # "lib/samagotchi/**/*.rb" -> ["lib/samagotchi", "lib/samagotchi/probe.rb"]
    def self.glob_read(dir, literal)
      head, tail = literal.split("**", 2)
      prefix = repo_path(dir, head.chomp("/"))
      return [] unless prefix && top?(prefix)

      expand_braces(prefix).map { |each| tree_probe(each, tail.to_s.split("/").last.to_s) }
    end

    def self.tree_probe(prefix, tail)
      ext = tail[/\*([\w.]+)\z/, 1] || ".rb"
      [prefix, "#{prefix.tr("*", "x")}/probe#{ext}"]
    end

    # "{lib,spec}" -> ["lib", "spec"]
    def self.expand_braces(prefix)
      return [prefix] unless (brace = prefix[/\A\{([^}]*)\}/, 1])

      brace.split(",").map { |top| prefix.sub(/\A\{[^}]*\}/, top) }
    end

    def self.top?(path) = TOP.include?(path.split("/").first.to_s.delete("{").split(",").first)

    # A path relative to the repo: "../" parts climb from the spec's folder,
    # anything else already is. nil when it leaves the repo.
    def self.repo_path(dir, rel)
      return rel unless rel.start_with?("../") || rel == ".."

      resolve(dir, rel)
    end

    def self.resolve(dir, rel)
      parts = dir.split("/")
      rel.split("/").each do |part|
        next if part == "." || part.empty?
        return nil if part == ".." && parts.empty?

        part == ".." ? parts.pop : parts.push(part)
      end
      parts.join("/")
    end
  end
end
