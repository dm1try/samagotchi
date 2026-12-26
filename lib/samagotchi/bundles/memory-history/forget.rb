# frozen_string_literal: true

class Plugin
  # Taking a memory out of the history: git can't change a commit, so a new
  # repo is made of the old one's commits without the memory's files, and
  # takes its place. No object with the old text is ever in the new one.
  class History
    # Every commit is read and written again.
    FORGET_LIMIT = 120

    # Takes +paths+ out of every commit. The ones that are files today are
    # then committed again, as they are now. Commits that held nothing else go,
    # the others get new ids.
    # @param paths [Array<String>] relative to the root
    def forget(paths)
      locked do |lock|
        git = open_repo(lock, seconds: FORGET_LIMIT)
        fresh = git.for_dir(File.join(@data_dir, NEW))
        create(fresh)
        # Only main: a branch or a tag someone made in the repo doesn't come along.
        git.pipe(["fast-export", "--reencode=no", "refs/heads/main", "--", ":(top)", *paths.map { |path| ":(top,exclude,literal)#{path}" }],
                 fresh, ["fast-import", "--quiet"], env: { "GIT_LITERAL_PATHSPECS" => nil })
        commit_today(fresh, paths)
        replace_repo
      end
    end

    # Deletes the whole history; the next change starts a new one.
    # @return [Boolean] false when there was none
    def forget_all
      locked { File.directory?(repo) ? (replace_repo || true) : false }
    end

    private

    # The new repo's last commit: today's files, or an empty one when the
    # repo would have no commit at all.
    def commit_today(git, paths)
      _, _, code = git.run("rev-parse", "--quiet", "--verify", "HEAD", ok: [0, 1])
      empty = code == 1
      unless empty
        git.run("read-tree", "HEAD")
        left, = git.run("log", "-1", "--format=%h", "--", *paths)
        raise Git::Error, "commit #{left.strip} still holds it, so nothing was changed" unless left.empty?
      end
      today = changed(git) & paths
      return if today.empty? && !empty

      commit(git, "forget", { "Seen-by-session" => @session_id }, today, whole: true, allow_empty: empty)
    end

    # NEW, when there is one, takes the repo's place; the old one is deleted.
    # A kill in between is finished by the next call (#finish_swap).
    def replace_repo
      File.rename(repo, File.join(@data_dir, OLD))
      finish_swap
    end
  end
end
