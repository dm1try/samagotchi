# frozen_string_literal: true

# The knowledge bundle's catalogs (manifest.yml plugin: parts:): which
# sources a catalog has, their max_age, when each was last refreshed and how
# that went, in catalog.json beside the catalog's index:
#   <data_dir>/projects/<key>/   a project's (ctx.project.key; worktrees share it)
#   <data_dir>/system/           a session in no project's
#   <data_dir>/catalogs/<name>/  a named catalog (catalog: NAME), shared across projects
# catalog.json is read without a lock and written (AtomicFile, 0600) only
# under the catalog's index.lock, which every write to the index takes too.
require "digest"
require "fileutils"
require "json"

class Plugin
  class Catalog
    # A catalog name or source name that can't be one: the message says why.
    class Error < StandardError; end

    FILE = "catalog.json"
    LOCK = "index.lock"
    NAME = /\A[a-z0-9][a-z0-9-]{0,31}\z/
    RESERVED = %w[system projects].freeze
    SOURCE_NAME = /\A[a-z0-9-]{1,32}\z/
    # A project key used as a folder name as it is when it looks like one.
    SAFE_KEY = /\A[A-Za-z0-9][A-Za-z0-9_.-]{0,80}\z/
    AGE = /\A(\d{1,4})([mhd])\z/
    UNITS = { "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

    # The catalog a call reads: the named one (+name+), else the project's
    # (+project+.key), else the system one.
    # @raise [Error] a name that can't be a catalog's
    def self.locate(data_dir, project:, name: nil)
      unless name.to_s.strip.empty?
        name = name.to_s.strip
        if !name.match?(NAME) || RESERVED.include?(name)
          raise Error, "catalog #{name.inspect} isn't a catalog name (a-z, 0-9 and -, at most 32; not system or projects)"
        end

        return new(File.join(data_dir, "catalogs", name), kind: :named, label: "catalog #{name}", name: name)
      end
      return new(File.join(data_dir, "system"), kind: :system, label: "system") unless project.key

      key = project.key.match?(SAFE_KEY) ? project.key : "p_#{Digest::SHA256.hexdigest(project.key)[0, 16]}"
      new(File.join(data_dir, "projects", key), kind: :project, label: "project #{project.key}")
    end

    # The named catalogs in +data_dir+.
    def self.named(data_dir)
      dir = File.join(data_dir, "catalogs")
      File.directory?(dir) ? Dir.children(dir).select { |name| File.file?(File.join(dir, name, FILE)) }.sort : []
    end

    # Seconds of a max_age (30m, 6h, 2d), nil for never.
    # @raise [Error] anything else
    def self.max_age_seconds(text)
      text = text.to_s.strip
      return nil if text == "never"

      match = text.match(AGE) or raise Error, "max_age #{text.inspect} isn't 30m, 6h, 2d … or never"
      match[1].to_i * UNITS.fetch(match[2])
    end

    attr_reader :dir, :kind, :label, :name

    def initialize(dir, kind:, label:, name: nil)
      @dir = dir
      @kind = kind
      @label = label
      @name = name
    end

    def named? = @kind == :named
    def path = File.join(@dir, FILE)
    def exists? = File.file?(path)

    # The catalog's data: {"sources" => [...], "removed_defaults" => [...],
    # "seeded" => bool, "notes" => [...]}.
    def load
      data = exists? ? JSON.parse(File.read(path)) : {}
      data = {} unless data.is_a?(Hash)
      { "sources" => [], "removed_defaults" => [], "seeded" => false, "notes" => [] }.merge(data)
    rescue JSON::ParserError, SystemCallError
      { "sources" => [], "removed_defaults" => [], "seeded" => false, "notes" => [] }
    end

    def sources = load["sources"]

    def source(name) = sources.find { |source| source["name"] == name }

    # The block, under the catalog's index.lock (made 0700 / 0600).
    def lock
      FileUtils.mkdir_p(@dir, mode: 0o700)
      File.open(File.join(@dir, LOCK), File::RDWR | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_EX)
        yield
      end
    end

    # Load, let the block change the data, save it; under the lock.
    # @return the block's value
    def update
      lock do
        data = load
        result = yield data
        Samagotchi::AtomicFile.write(path, "#{JSON.pretty_generate(data)}\n", perm: 0o600)
        result
      end
    end

    # The block with +source+'s refresh lock held, without waiting: false
    # when another refresh holds it (in this process or another).
    def with_source_lock(source)
      dir = File.join(@dir, "sources")
      FileUtils.mkdir_p(dir, mode: 0o700)
      File.open(File.join(dir, "#{source}.lock"), File::RDWR | File::CREAT, 0o600) do |file|
        return false unless file.flock(File::LOCK_EX | File::LOCK_NB)

        yield
        true
      end
    end

    # Whether +source+ is due a refresh at +now+ (epoch seconds): never
    # refreshed, or older than its max_age (never: once indexed, never).
    # Reads the catalog's record only: no walk, no stat.
    def self.stale?(source, now)
      refreshed = source["refreshed_at"]
      return true if refreshed.nil?

      age = source["max_age_seconds"]
      !age.nil? && now - refreshed.to_i > age
    end

    # A free source name: +base+, else base-2, base-3 …
    def self.free_name(base, taken)
      return base unless taken.include?(base)

      (2..).each do |n|
        name = "#{base[0, 32 - n.to_s.size - 1]}-#{n}"
        return name unless taken.include?(name)
      end
    end

    # +text+ as a source name's words: a-z, 0-9 and -.
    def self.slug(text)
      slug = text.to_s.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
      slug.empty? ? "source" : slug[0, 24].sub(/-+\z/, "")
    end
  end
end
