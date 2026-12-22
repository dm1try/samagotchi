# frozen_string_literal: true

require_relative "owner_lock"
require_relative "paths"

module Samagotchi
  # One `chi update` at a time per chi home, chi web's included: RubyGems
  # deletes a gem's folder before it unpacks it, so two installs of one gem at
  # once break each other. An OwnerLock (kind "update") in a folder beside
  # home.json, in the config home whatever the state home is; the bundles an
  # update writes are there too. The kernel frees it when its process dies or
  # execs the new chi (which takes it again); the file stays and blocks nothing.
  module UpdateLock
    KIND = "update"
    # Seconds .acquire retries: #holder's look (chi web's) can block a taker
    # for a moment.
    WAIT = 0.5

    module_function

    # @return [String]
    def dir(env: ENV) = File.join(Paths.config_home(env: env), Paths::APP_DIR, "update")

    # @return [OwnerLock, nil] nil when another update holds it
    # @raise [SystemCallError] when the lock file can't be opened
    def acquire(wait: WAIT) = OwnerLock.acquire(dir, kind: KIND, wait: wait)

    # @return [OwnerLock::Owner, nil] the update that runs now
    def holder = OwnerLock.owner(dir)

    # A lock file that can't be read is no running update: the update that
    # tries to take it says why it can't.
    def held?
      !holder.nil?
    rescue SystemCallError
      false
    end
  end
end
