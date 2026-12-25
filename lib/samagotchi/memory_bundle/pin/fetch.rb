# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require "yaml"
require_relative "../../bundle_manifest"
require_relative "../../git_env"
require_relative "../pin"
require_relative "../shas"
require_relative "files"

module Samagotchi
  module MemoryBundle
    class Pin
      # Gets a pinned bundle out of its repo and checks it against the pin. No
      # question is asked (GitEnv::NO_PROMPT); there is no time limit.
      #
      # It makes its own small checkout, not SourceNormalizer's clone: there the
      # user's git settings and the repo's .gitattributes change the files'
      # bytes, and a branch with the tag's name wins over the tag. The user's
      # own address rewrites (url.insteadOf: a mirror, a login) do apply: the
      # pin's commit and digest still decide what is taken.
      module Fetch
        # What a user's git config may not change here: links stay links (to be
        # refused), no hook or file watcher runs, and no upkeep works on in a
        # folder that is about to go.
        GIT = ["git", *GitEnv::NO_PROMPT_ARGS, "-c", "core.symlinks=true", "-c", "core.hooksPath=#{File::NULL}",
               "-c", "core.fsmonitor=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0"].freeze
        # Files come out as committed. .git/info/attributes wins over the
        # repo's .gitattributes and the user's.
        ATTRIBUTES = "* -text -eol -ident -filter -working-tree-encoding\n"

        module_function

        # Yields a folder that holds exactly the pinned files, and the repo's
        # paths that were left out. The folder is removed after the block.
        # @param pin [Pin]
        # @return what the block returns
        # @raise [Pin::Error] when it can't be fetched, or isn't what the pin says
        def call(pin)
          # Pin.new and #with check nothing, and the name becomes a folder's.
          pin = Pin.read(pin.to_h)
          Dir.mktmpdir("chi-pin-") do |tmp|
            dir, left_out, = checked(tmp, pin.name, pin.repo, pin.tag, pin: pin)
            yield dir, left_out
          end
        end

        # The pin of what +tag+ gives now, after the same checks.
        # @return [Pin]
        # @raise [Pin::Error]
        def resolve(name:, repo:, tag:)
          { name: name, repo: repo, tag: tag }.each { |field, value| Pin.check(field, value) }
          Dir.mktmpdir("chi-pin-") do |tmp|
            *, commit, digest = checked(tmp, name, repo, tag)
            Pin.new(name: name, repo: repo, tag: tag, commit: commit, digest: digest)
          end
        end

        # @param pin [Pin, nil] what commit and digest must be
        # @return [Array(String, Array<String>, String, String)] the folder of the
        #   bundle's files, the left-out paths, the tag's commit, the digest
        def checked(tmp, name, repo, tag, pin: nil)
          # Both folders end in the name: Shas' messages show it.
          checkout = File.join(tmp, "repo", name)
          dir = File.join(tmp, "bundle", name)
          commit = check_out(checkout, repo, tag, pin&.commit)
          files, left_out = Files.split(checkout)
          check_manifest(BundleManifest.read(dir: checkout), name, tag)
          move(files, checkout, dir)
          check_shas(dir)
          digest = Files.digest(dir)
          if pin && digest != pin.digest
            raise Error, "the files' digest is #{digest}, the pin says #{pin.digest}: the commit is the right one, " \
                         "so the pin itself is wrong; make it again from the tag"
          end

          [dir, left_out, commit, digest]
        rescue Error, Shas::Error, Psych::Exception => e
          raise Error, "#{name} #{tag} from #{repo}: #{e.message}"
        end
        private_class_method :checked

        # Puts the tag's files in +dir+, without .git.
        # @param expected [String, nil] the commit the tag must point at
        # @return [String] the tag's commit
        def check_out(dir, repo, tag, expected)
          FileUtils.mkdir_p(dir)
          # sha1, whatever the user's default is: a pin's commit is one.
          git(dir, "init", "--quiet", "--template=", "--object-format=sha1")
          FileUtils.mkdir_p(File.join(dir, ".git/info"))
          File.write(File.join(dir, ".git/info/attributes"), ATTRIBUTES)
          # refs/tags/: a branch may have the same name.
          git(dir, "fetch", "--quiet", "--depth", "1", "--", repo, "refs/tags/#{tag}")
          # An annotated tag is an object of its own: its commit is what counts.
          commit = git(dir, "rev-parse", "--verify", "FETCH_HEAD^{commit}").strip
          if expected && commit != expected
            raise Error, "the tag points at commit #{commit}, the pin says #{expected}: the tag was moved. " \
                         "Don't use it: ask for a new version under a new tag, and pin that"
          end

          check_tree(dir, commit)
          git(dir, "checkout", "--quiet", "--detach", commit)
          FileUtils.rm_rf(File.join(dir, ".git"))
          commit
        end
        private_class_method :check_out

        # What a checkout would hide: a submodule (it leaves an empty folder),
        # and two paths that fall on one file or folder.
        def check_tree(dir, commit)
          paths = git(dir, "ls-tree", "-r", "-z", commit).b.split("\0").map do |line|
            entry, path = line.split("\t", 2)
            Files.check_ascii(path)
            next path unless entry.start_with?("160000 ")

            raise Error, "#{path.inspect} is a submodule: a pinned bundle's repo holds only regular files (put the files themselves there)"
          end
          one, other = Files.clash(paths)
          return unless one

          raise Error, "#{one.inspect} and #{other.inspect} are one place on some disks (a Mac's doesn't tell A from a): rename one of them"
        end
        private_class_method :check_tree

        def check_manifest(manifest, name, tag)
          unless manifest.name == name
            raise Error, "its manifest names the bundle #{manifest.name.inspect}, the pin says #{name.inspect}: " \
                         "check the repo's address, or pin it by that name"
          end
          return if "v#{manifest.version}" == tag

          raise Error, "its manifest says version #{manifest.version}, the tag says #{tag.delete_prefix("v")}: " \
                       "release it again with one version in both"
        end
        private_class_method :check_manifest

        def move(files, from, to)
          files.each do |path|
            FileUtils.mkdir_p(File.dirname(File.join(to, path)))
            File.rename(File.join(from, path), File.join(to, path))
          end
        end
        private_class_method :move

        def check_shas(dir)
          stale = Shas.stale(dir)
          return if stale.empty?

          raise Error, "its manifest has a wrong or no sha256 for #{stale.map(&:file).join(", ")}: " \
                       "run chi bundle check --fix in the bundle's repo and release a new version"
        end
        private_class_method :check_shas

        # @return [String] what git printed
        def git(dir, command, *)
          out, err, status = Open3.capture3(GitEnv::NO_PROMPT, *GIT, command, *, chdir: dir, stdin_data: "")
          return out if status.success?

          raise Error, "git #{command} failed: #{err.scrub.strip}"
        rescue Errno::ENOENT => e
          raise Error, "git can't be run: #{e.message}"
        end
        private_class_method :git
      end
    end
  end
end
