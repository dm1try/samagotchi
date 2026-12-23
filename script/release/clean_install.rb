# frozen_string_literal: true

require "bundler"
require "fileutils"
require "tmpdir"
require_relative "../../lib/samagotchi/process_group"

# `rake release:check`'s last step: the built gem installed into an empty gem
# home, docs included as a user's plain `gem install samagotchi` builds them,
# and its chi run there with an empty HOME.
module CleanInstall
  class Error < StandardError; end

  # A normal install, its dependencies' docs included, takes about 20 s; a
  # docs build that never ends must fail the check, not hang it.
  LIMIT_SEC = 300
  STOP_GRACE_SEC = 5
  POLL_SEC = 0.1

  module_function

  # @raise [Error] what failed: the install, its docs, its time or chi
  def check!(gem_file, version, limit: LIMIT_SEC)
    Dir.mktmpdir("samagotchi-release-check-") do |tmp|
      gem_home = File.join(tmp, "gems")
      env = env(gem_home, File.join(tmp, "home"))
      FileUtils.mkdir_p(env["HOME"])
      Bundler.with_unbundled_env do
        late = "gem install did not finish in #{limit} s: with docs on (RubyGems' default) a user's install hangs too"
        run_timed(install_env(env), install_argv(gem_file, gem_home), limit: limit, late: late)
        check_docs!(gem_home, version)
        run_chi(env, File.join(gem_home, "bin", "chi"), version)
      end
    end
  end

  def env(gem_home, home)
    {
      "GEM_HOME" => gem_home, "GEM_PATH" => gem_home, "HOME" => home,
      "XDG_CONFIG_HOME" => File.join(home, ".config"), "XDG_STATE_HOME" => File.join(home, ".local/state"),
      "XDG_DATA_HOME" => File.join(home, ".local/share"), "XDG_CACHE_HOME" => File.join(home, ".cache"),
      "SAMAGOTCHI_DEFAULT_MODEL" => nil, "SAMAGOTCHI_LOG_DISABLE" => "true"
    }
  end

  # Since Ruby 4.0 rdoc is a bundled gem in Ruby's own gem folder: with only
  # the empty gem home on GEM_PATH, `gem install` finds no rdoc and builds no
  # docs, without a word. The install alone sees that folder; chi doesn't.
  def install_env(env)
    env.merge("GEM_PATH" => [env["GEM_HOME"], Gem.default_dir].join(File::PATH_SEPARATOR))
  end

  # --document=ri is RubyGems' default, said aloud so that no gemrc (GEMRC,
  # the system's) with --no-document turns it off. --install-dir installs
  # every dependency there, also those Ruby's own gem folder has.
  def install_argv(gem_file, gem_home)
    ["gem", "install", gem_file, "--document=ri", "--install-dir", gem_home]
  end

  def check_docs!(gem_home, version)
    ri = File.join(gem_home, "doc", "samagotchi-#{version}", "ri")
    return if Dir.exist?(ri)

    raise Error, "gem install built no docs (no #{ri}): the check would not see an install that hangs on them"
  end

  def run_chi(env, chi, version)
    out = IO.popen(env, [chi, "--version"], &:read)
    puts out
    raise Error, "chi --version printed #{out.inspect}, not \"chi #{version}\"" unless out.strip == "chi #{version}"

    [%w[self], %w[bundle list]].each do |args|
      system(env, chi, *args) or raise Error, "chi #{args.join(" ")} failed"
    end
  end

  # Runs +argv+ in a process group of its own; past +limit+ seconds, or when
  # this process is interrupted, the group is stopped with all it started.
  # @param late [String] the error's text when the time is over
  def run_timed(env, argv, limit:, late:)
    puts argv.join(" ")
    pid = Samagotchi::ProcessGroup.spawn(env, *argv, in: File::NULL)
    status = nil
    ended = -> { status ||= Process.wait2(pid, Process::WNOHANG)&.last }
    in_time = Samagotchi::ProcessGroup.wait_for(ended, limit, POLL_SEC, ->(seconds) { sleep(seconds) })
    raise Error, late unless in_time
    raise Error, "#{argv.join(" ")} failed (#{status})" unless status.success?
  ensure
    if pid && !status
      gone = -> { ended.call && !Samagotchi::ProcessGroup.group_alive?(pid) }
      Samagotchi::ProcessGroup.stop(pid, grace: STOP_GRACE_SEC, poll: POLL_SEC, stopped: gone)
    end
  end
end
