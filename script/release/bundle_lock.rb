# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../../lib/samagotchi/bundle_manifest"
require_relative "../../lib/samagotchi/git_env"
require_relative "../../lib/samagotchi/memory_bundle/pin/fetch"
require_relative "../../lib/samagotchi/version"

# bundles.lock.yml: the shipped bundles that live in their own git repo, one
# pin each (MemoryBundle::Pin). Their folder here is a copy: `rake
# bundles:pull` writes it, `rake bundles:check` holds it to its pin.
# Every method takes the repository root, as in ReleaseTools.
module BundleLock
  FILE = "bundles.lock.yml"
  BUNDLES_DIR = "lib/samagotchi/bundles"
  HEADER = <<~TEXT
    # The bundles that live in a git repo of their own. Their folder in
    # lib/samagotchi/bundles/ is a copy of the version named here: change the
    # bundle in its repo and tag it, then run rake 'bundles:pull[NAME,vX.Y.Z]'
    # (docs/releasing.md). That task writes this file: don't edit it by hand.
  TEXT
  # The Finder puts these anywhere: never a bundle's, never a problem.
  FINDER_FILE = ".DS_Store"

  Pin = Samagotchi::MemoryBundle::Pin

  class Error < StandardError; end

  module_function

  # @return [Hash{String => Hash}] each locked bundle's fields, as they are in
  #   the file; {} without a file, or with nothing in it or under bundles:
  # @raise [Error]
  def entries(root)
    path = File.join(root, FILE)
    return {} unless File.exist?(path)

    # Only nil is empty: a false must not read as a lock without copies.
    data = YAML.safe_load_file(path)
    bundles = data.is_a?(Hash) ? data["bundles"] : data
    return {} if bundles.nil?
    return bundles if bundles.is_a?(Hash) && bundles.values.all?(Hash)

    raise Error, "#{FILE}: it needs `bundles:` with the fields of a pin under each name (git has the last good one)"
  rescue Psych::Exception => e
    raise Error, "#{FILE} doesn't read: #{e.message} (git has the last good one)"
  end

  # The bundle folders among +dirs+ that are written in this repo, not copies:
  # what `rake bundles:sha` and release:bump may change.
  def own(root, dirs)
    locked = entries(root)
    dirs.reject { |dir| locked.key?(File.basename(dir)) }
  end

  # Where a locked bundle's folder isn't what its pin says, one line each. It
  # reads files only: no git, no network.
  # @return [Array<String>]
  def problems(root)
    entries(root).filter_map do |name, fields|
      # A pull takes no missing folder: git is the way back.
      rel = "#{BUNDLES_DIR}/#{name}"
      unless Dir.exist?(File.join(root, rel))
        next "#{name}: there is no #{rel}: git has it (git checkout -- #{rel}, or from before the commit that removed it)"
      end

      problem = problem(root, name, fields) or next
      "#{name}: #{problem} (it is a copy: change it in #{fields["repo"] || "its own repo"}, tag it, " \
        "then rake 'bundles:pull[#{name},vX.Y.Z]')"
    end
  rescue Error => e
    [e.message]
  end

  # @return [String, nil] the first thing that is wrong
  def problem(root, name, fields)
    pin = Pin.read(fields.merge("name" => name))
    dir = folder(root, name)
    left_out = Pin::Files.split(dir).last.reject { |path| finder?(path) }
    return "#{left_out.join(", ")} doesn't belong in the copy" unless left_out.empty?

    manifest = Samagotchi::BundleManifest.read(dir: dir)
    return "its manifest names the bundle #{manifest.name.inspect}" unless manifest.name == name
    return "its manifest says version #{manifest.version}, #{FILE} says #{pin.tag}" unless "v#{manifest.version}" == pin.tag

    "its files are not those of #{pin.tag}" unless Pin::Files.digest(dir) == pin.digest
  rescue Pin::Error, SystemCallError => e
    e.message
  end
  private_class_method :problem

  # Copies the bundle's version +tag+ into its folder and locks it. Nothing is
  # written when it raises.
  # @param repo [String, nil] the repo's address: only the first pull needs it
  # @return [Array<String>] what it did, in lines
  # @raise [Error, Pin::Error]
  def pull!(root, name, tag, repo: nil)
    Pin.check(:name, name)
    Pin.check(:tag, tag)
    raise Error, "there is no #{BUNDLES_DIR}/#{name}: a pull replaces the folder of a bundle chi ships" unless Dir.exist?(folder(root, name))

    fields = entries(root)[name]
    locked = fields && Pin.read(fields.merge("name" => name))
    refuse_older(root, name, tag, locked)
    pin = Pin::Fetch.resolve(name: name, tag: tag, repo: address(name, tag, repo, locked))
    if locked&.tag == tag
      refuse_moved(pin, locked)
      return ["#{name} #{tag} is already there."] unless problem(root, name, fields)
    end
    refuse_uncommitted(root, name)

    Pin::Fetch.call(pin) do |dir, left_out|
      check_new(root, dir, name)
      old_tag = locked&.tag || "v#{folder_version(root, name)}"
      changes = changes(folder(root, name), dir)
      swap(root, pin, dir)
      ["#{name}: #{old_tag} -> #{tag}, commit #{pin.commit}", *changes, *line("left out", left_out)]
    end
  end

  def folder(root, name) = File.join(root, BUNDLES_DIR, name)
  private_class_method :folder

  def finder?(path) = File.basename(path) == FINDER_FILE
  private_class_method :finder?

  def folder_version(root, name)
    Samagotchi::BundleManifest.read(dir: folder(root, name)).version
  rescue Samagotchi::BundleManifest::ValidationError => e
    raise Error, e.message
  end
  private_class_method :folder_version

  def address(name, tag, repo, locked)
    if locked
      return locked.repo if [nil, locked.repo].include?(repo)

      raise Error, "#{name} comes from #{locked.repo} (#{FILE}), not from #{repo}"
    end
    repo or raise Error, "the first pull of #{name} needs its repo's address: rake 'bundles:pull[#{name},#{tag},https://...]'"
  end
  private_class_method :address

  # A locked bundle is compared with the lock: its folder may be damaged.
  def refuse_older(root, name, tag, locked)
    have = locked ? locked.tag.delete_prefix("v") : folder_version(root, name)
    order = Gem::Version.new(tag.delete_prefix("v")) <=> Gem::Version.new(have)
    return if order.positive? || (locked && order.zero?)

    raise Error, "#{name} is at #{have} here: a pull takes only a higher version, not #{tag}"
  end
  private_class_method :refuse_older

  def refuse_moved(pin, locked)
    return if pin == locked

    raise Error, "#{pin.name} #{pin.tag} is not what #{FILE} has: commit #{pin.commit} and #{pin.digest} now, " \
                 "commit #{locked.commit} and #{locked.digest} there. A tag must never move: release a new version"
  end
  private_class_method :refuse_moved

  # Ignored files count too: the swap would delete them.
  def refuse_uncommitted(root, name)
    out, = git(root, "status", "--porcelain", "-z", "--no-renames", "--untracked-files=all", "--ignored", "--",
               "#{BUNDLES_DIR}/#{name}")
    paths = out.split("\0").map { |entry| entry[3..] }.reject { |path| finder?(path) }
    return if paths.empty?

    raise Error, "#{BUNDLES_DIR}/#{name} has changes git doesn't have (commit or remove them first): #{paths.join(", ")}"
  end
  private_class_method :refuse_uncommitted

  # What the fetched files must be for chi's repo.
  def check_new(root, dir, name)
    Pin.check_requires_chi(dir, Samagotchi::VERSION)
    files = paths(dir)
    unlisted = files.grep(%r{\A[^/]+\.md\z}) - Samagotchi::BundleManifest.read(dir: dir).files.keys
    unless unlisted.empty?
      raise Error, "#{name} has #{unlisted.join(", ")} at the top, which its manifest's files: doesn't list: " \
                   "list it, or rename it (LICENSE.md: LICENSE)"
    end

    out, = git(root, "check-ignore", "-z", "--stdin", ok: [0, 1],
                                                      stdin: files.map { |path| "#{BUNDLES_DIR}/#{name}/#{path}\0" }.join)
    return if out.empty?

    raise Error, "this repo's git ignores #{out.split("\0").join(", ")}: it would be missing from the commit (rename it in the bundle's repo)"
  end
  private_class_method :check_new

  # The new folder and lock are made ready on the same disk, so what is left
  # are renames; the lock's is the last. The old folder comes back when one
  # fails, and goes with the stage folder when none does.
  def swap(root, pin, dir)
    FileUtils.mkdir_p(File.join(root, "tmp"))
    Dir.mktmpdir("bundles-pull-", File.join(root, "tmp")) do |stage|
      target = folder(root, pin.name)
      fresh, old, lock = %w[new old lock].map { |part| File.join(stage, part) }
      FileUtils.cp_r(dir, fresh)
      File.write(lock, lock_text(entries(root).merge(pin.name => pin.to_h.except("name"))))
      done = false
      begin
        File.rename(target, old)
        File.rename(fresh, target)
        File.rename(lock, File.join(root, FILE))
        done = true
      ensure
        put_back(old, target, fresh) if !done && Dir.exist?(old)
      end
    end
  end
  private_class_method :swap

  def put_back(old, target, fresh)
    File.rename(target, fresh) if Dir.exist?(target)
    File.rename(old, target)
  end
  private_class_method :put_back

  def lock_text(bundles) = HEADER + YAML.dump({ "bundles" => bundles.sort.to_h }).delete_prefix("---\n")
  private_class_method :lock_text

  # @return [Array<String>] which files are new, other or gone
  def changes(old_dir, new_dir)
    old, new = [old_dir, new_dir].map do |dir|
      paths(dir).to_h { |path| [path, File.join(dir, path).then { |file| [File.executable?(file), File.binread(file)] }] }
    end
    [*line("added", new.keys - old.keys),
     *line("changed", (new.keys & old.keys).reject { |path| new[path] == old[path] }),
     *line("removed", old.keys - new.keys)]
  end
  private_class_method :changes

  def paths(dir)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).select { |path| File.file?(File.join(dir, path)) }
       .reject { |path| finder?(path) }
  end
  private_class_method :paths

  def line(word, paths) = paths.empty? ? [] : ["  #{word}: #{paths.join(", ")}"]
  private_class_method :line

  def git(root, *, ok: [0], stdin: "")
    out, err, status = Open3.capture3(Samagotchi::GitEnv::UNSET, "git", "-C", root, *, stdin_data: stdin)
    return out if ok.include?(status.exitstatus)

    raise Error, "git in #{root} failed: #{err.strip}"
  end
  private_class_method :git
end
