# frozen_string_literal: true

require_relative "memory_paths"

module Samagotchi
  # Which project a folder belongs to, for scoping session lists (web and
  # terminal alike): the project root memories use (MemoryPaths.lookup), so
  # every worktree and subfolder of one repository, or every subfolder of a
  # folder marked by `chi project init`, is one project. A folder in neither
  # has no project (nil): its scope is "all".
  module ProjectScope
    module_function

    # @param cache [Hash, nil] folder → root, reused across one listing
    # @return [String, nil]
    def root_for(dir, cache: nil)
      dir = dir.to_s
      return nil if dir.empty?
      return cache[dir] if cache&.key?(dir)

      root = project_for(dir)&.root
      cache[dir] = root if cache
      root
    end

    # +dir+'s project (MemoryPaths::ProjectLookup: its root and, for a
    # marked project, its id), or nil in none.
    def project_for(dir)
      dir = dir.to_s
      return nil if dir.empty?

      found = MemoryPaths.lookup(File.expand_path(dir))
      found.project? ? found : nil
    end

    # One project's sessions, over one listing: those saved under its root
    # and, for a marked project (+id+), those saved with its id under another
    # path, so a moved folder keeps its sessions. A copy had the same id too:
    # its sessions stay its own (MemoryPaths.apart?). Each other path is
    # looked at once, and only one saved with this id.
    class Members
      # @param root [String, nil] the project's root; nil: the sessions in none
      # @param id [String, nil] its marker's id
      # @param cache [Hash] ProjectScope.root_for's
      def initialize(root:, id: nil, cache: {})
        @root = root
        @id = id
        @cache = cache
        @apart = {}
      end

      # @param session [Session] a Session.list summary
      def include?(session)
        root = session.project_root(cache: @cache)
        return true if root == @root

        !@id.nil? && session.project_id == @id && !apart?(root)
      end

      private

      def apart?(root)
        @apart.fetch(root) { @apart[root] = MemoryPaths.apart?(@root, root, id: @id) }
      end
    end
  end
end
