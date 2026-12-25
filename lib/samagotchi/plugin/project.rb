# frozen_string_literal: true

require_relative "../memory_paths"
require_relative "../guardrails/chi_dirs"
require_relative "../guardrails/review_paths"

module Samagotchi
  module Plugin
    # ctx.project (docs/plugins.md): the project a session's folder belongs
    # to, as chi's memories find it (MemoryPaths.lookup, the same lookup
    # Session#project_root's fallback makes), frozen. Every linked worktree
    # of a repository is its main checkout's project.
    #
    # +kind+                :git, :marker (a `chi project init` folder) or :none
    # +root+                the project root (a git repository's main checkout, the
    #                       marked folder), nil for :none
    # +project_id+          the marked project's id, nil for git and :none
    # +key+                 the memories key (`<name>_<hash>` or the marker's id),
    #                       nil for :none or a key in conflict
    # +memories_dir+        the project scope's memories folder, the one memory_read
    #                       and memory_write use here: for :none too (a folder in no
    #                       project keeps its own, keyed by its real path, as the
    #                       worker's own folder is); nil for a key in conflict
    # +system_memories_dir+ the system scope's
    # +chi_dirs+            chi's state dir, config dir (memories, installed bundles)
    #                       and an outside hooks dir (Guardrails::ChiDirs.review)
    Project = Data.define(:kind, :root, :project_id, :key, :memories_dir, :system_memories_dir, :chi_dirs) do
      # The project +cwd+ belongs to. A key MemoryPaths refuses (another
      # project's folder holds the id) leaves +key+ and +memories_dir+ nil:
      # the memory tools refuse that folder too.
      # @param env [Hash] where the config dir (the memories) is read from
      # @return [Project]
      def self.for(cwd, env: ENV)
        found = MemoryPaths.lookup(cwd.to_s)
        key = found.project? ? conflict_free { MemoryPaths.key_for(root: found.root, id: found.id, env: env) } : nil
        memories = conflict_free { MemoryPaths.scope_dir("project", env: env, cwd: real_folder(cwd.to_s)) }
        new(kind: found.kind, root: found.project? ? found.root.dup.freeze : nil, project_id: found.id&.dup&.freeze,
            key: key&.dup&.freeze, memories_dir: memories&.dup&.freeze,
            system_memories_dir: MemoryPaths.system_dir(env: env).freeze,
            chi_dirs: Guardrails::ChiDirs.review.map { |dir| dir.to_s.dup.freeze }.freeze)
      end

      def self.conflict_free
        yield
      rescue MemoryPaths::ProjectIdConflict
        nil
      end

      # +cwd+ with no link in its path; as given when it is gone. Only for
      # +memories_dir+: +key+ and +root+ name what bundles stored under them.
      def self.real_folder(cwd)
        File.realpath(cwd)
      rescue SystemCallError
        cwd
      end
      private_class_method :conflict_free, :real_folder

      # Whether an absolute +path+ (a folder to read, as given and as it
      # resolves) is one a participant's turn never reads: chi's own dirs,
      # the home secret dirs and files (~/.ssh, ~/.netrc…), or a secret's
      # name (Guardrails::ReviewPaths#secret_refusal).
      def secret_root?(path)
        !Guardrails::ReviewPaths.new(root: "", denied_dirs: chi_dirs).secret_refusal([path.to_s]).nil?
      end

      # Whether a file's +relative_path+ (inside a folder already allowed) is
      # named like a secret: .env*, credentials, keys, .git configs…
      # (Guardrails::ReviewPaths.secret_name?: the name half only, not chi's
      # dirs, so a folder under the state dir isn't secret file by file).
      def secret_name?(relative_path) = Guardrails::ReviewPaths.secret_name?(relative_path.to_s)
    end
  end
end
