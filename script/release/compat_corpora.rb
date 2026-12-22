# frozen_string_literal: true

require "fileutils"

# The released compat corpora in the tree (spec/compat/X.Y.Z/): which ones
# stay, and whether a release's own is there and tracked. ReleaseTools writes
# them (write_compat_corpus!) and calls this (docs/releasing.md).
module CompatCorpora
  # The releases kept: the readers check the newest two
  # (CompatCorpus.versions_to_check), one more is spare.
  KEPT = 3
  VERSION = /\A\d+\.\d+\.\d+(?:\.[0-9A-Za-z.]+)?\z/

  module_function

  # Deletes the corpora past the newest KEPT.
  # @return [Array<String>] the versions deleted, oldest first
  def drop_old!(root)
    dir = File.join(root, "spec", "compat")
    versions = Dir.children(dir).select { |name| name.match?(VERSION) && File.directory?(File.join(dir, name)) }
    versions.sort_by { |version| Gem::Version.new(version) }[...-KEPT]
      .each { |version| FileUtils.rm_r(File.join(dir, version)) }
  end

  # @return [String, nil] what is wrong with +version+'s corpus: missing,
  #   empty, or not all tracked
  def problem(root, version)
    relative = "spec/compat/#{version}"
    directory = File.join(root, relative)
    return "#{relative} is missing" unless Dir.exist?(directory)

    files = Dir.glob(File.join(directory, "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
    return "#{relative} is empty" if files.empty?

    tracked, ok = ReleaseTools.git(root, "ls-files", "-z", "--", relative)
    raise ReleaseTools::Error, "git ls-files failed: #{tracked}" unless ok

    tracked = tracked.split("\0")
    untracked = files.map { |path| path.delete_prefix("#{File.expand_path(root)}/") } - tracked
    return "#{relative} has untracked files: #{untracked.join(", ")}" unless untracked.empty?

    "#{relative} has no tracked files" if tracked.empty?
  end
end
