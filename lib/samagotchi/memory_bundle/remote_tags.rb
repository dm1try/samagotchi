# frozen_string_literal: true

require_relative "../git_env"
require_relative "../process_group"
require_relative "listing"
require_relative "source"

module Samagotchi
  module MemoryBundle
    # Whether the git address a bundle came from has a newer version: its
    # highest v1.2.3 (or 1.2.3) tag, read with `git ls-remote`, against the
    # installed version. For `chi update`'s rows of the bundles chi doesn't
    # ship; nothing is cloned or changed. One object is one run: the addresses
    # share its time limit.
    #
    # It never asks for anything: no terminal, askpass program or credential
    # window (the user's credential helpers still answer), and no ssh, also
    # when a url.insteadOf of the user's turns the address into one.
    class RemoteTags
      # A newer version, and what installs it.
      Newer = Data.define(:version, :command)

      # Other sources are not asked: a folder or archive has no tags, and ssh
      # may ask on the terminal.
      ASKED = %r{\A(?:https?|file)://}
      VERSION_TAG = /\Av?(\d+\.\d+\.\d+)\z/
      EACH_SEC = 5
      TOTAL_SEC = 10
      STOP_GRACE_SEC = 0.5
      POLL_SEC = 0.02

      # An empty GIT_ASKPASS also turns core.askPass and SSH_ASKPASS off.
      # GCM_INTERACTIVE is Git Credential Manager's, for a git older than
      # credential.interactive.
      ENV_SET = GitEnv::UNSET.merge("GIT_TERMINAL_PROMPT" => "0", "GIT_ASKPASS" => "", "GCM_INTERACTIVE" => "never",
                                    "GIT_ALLOW_PROTOCOL" => "http:https:file").freeze
      LS_REMOTE = ["-c", "credential.interactive=false", "ls-remote", "--tags", "--refs", "--"].freeze

      # @param git [String] the git to run
      # @param each_sec [Numeric] the limit for one address
      # @param total_sec [Numeric] the limit for all of them; the rest aren't asked
      def initialize(git: "git", each_sec: EACH_SEC, total_sec: TOTAL_SEC)
        @git = git
        @each_sec = each_sec
        @left = total_sec
      end

      # @param bundle [InstalledBundles::Record]
      # @return [Newer, Symbol, nil] :unknown when the host didn't answer (in
      #   time); nil when there is nothing newer, or nowhere to ask
      def newer(bundle)
        source = bundle.source.to_s.strip
        return nil if bundle.dev || !source.match?(ASKED)

        url, ref = SourceNormalizer.strip_git_ref(source)
        tags = tags_of(url)
        return :unknown unless tags

        tag = tags.grep(VERSION_TAG).max_by { |name| Gem::Version.new(name[VERSION_TAG, 1]) }
        # Installed from that very tag: its manifest just names an older version.
        return nil if tag.nil? || tag == ref

        version = tag[VERSION_TAG, 1]
        return nil unless Listing.newer?(version, bundle.version)

        # The plain name installs the recorded source again: the same tag.
        Newer.new(version: version, command: "chi bundle upgrade #{tags.include?(ref) ? "#{url}##{tag}" : bundle.name}")
      end

      private

      # @return [Array<String>, nil] nil when they couldn't be read
      def tags_of(url)
        return nil unless @left.positive?

        started = ProcessGroup.monotonic
        ls_remote(url, [@each_sec, @left].min)&.scan(%r{\trefs/tags/(.+)$})&.flatten
      rescue SystemCallError # no git
        nil
      ensure
        @left -= ProcessGroup.monotonic - started if started
      end

      # @return [String, nil] what git printed, nil when it failed or took too long
      def ls_remote(url, seconds)
        out, input = IO.pipe
        # From /: a repo's own config in the current folder has no say.
        pid = ProcessGroup.spawn(ENV_SET, @git, *LS_REMOTE, url, in: File::NULL, out: input, err: File::NULL, chdir: "/")
        input.close
        reader = ProcessGroup::PipeReader.new(out)
        status = nil
        reaped = -> { status ||= Process.wait2(pid, Process::WNOHANG)&.last }
        ended = ProcessGroup.wait_for(-> { reaped.call && reader.done? }, seconds, POLL_SEC, method(:sleep))
        reader.text.scrub if ended && status.success?
      ensure
        # Also on a Ctrl-C, which git's own group doesn't get.
        if pid && !ended
          ProcessGroup.stop(pid, grace: STOP_GRACE_SEC, poll: POLL_SEC,
                                 stopped: -> { reaped.call && !ProcessGroup.group_alive?(pid) })
        end
        reader&.finish(poll: 0, grace: STOP_GRACE_SEC)
        [out, input].compact.each(&:close)
      end
    end
  end
end
