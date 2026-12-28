# frozen_string_literal: true

require_relative "failure_line"
require_relative "paths"

module Samagotchi
  # A session's folder was deleted (a removed worktree) while its worker runs
  # in it: no tool can run there, and the worker's own folder doesn't come
  # back when the path does, so it takes a restart. A turn that only answers
  # still works. Checked before each tool call (ToolRunner#run: its message is
  # the turn's line in every UI, UserError) and before a `!cmd`. A moved folder
  # isn't one: the worker moved with it.
  class SessionFolderGone < StandardError
    include UserError

    # @param folder [String] the session's working directory
    # @param session [Session, nil]
    # @raise [SessionFolderGone] this process's folder is gone
    def self.check!(folder, session)
      Dir.pwd
    rescue Errno::ENOENT
      raise new(folder, session&.id)
    end

    # @param folder [String] the session's working directory
    # @param session_id [String, nil]
    def initialize(folder, session_id)
      restart = "chi sessions restart #{session_id || "ID"}"
      shown = Paths.tilde(folder.to_s)
      super(if File.directory?(folder.to_s)
              "this session's folder #{shown} was deleted and made again, so its tools can't run until a restart: #{restart}"
            else
              "this session's folder is gone: #{shown} (deleted), so its tools can't run. Put it back " \
                "(a git worktree: git worktree add) and run #{restart}, or start a new session in another folder"
            end)
    end
  end
end
