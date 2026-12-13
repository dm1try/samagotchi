# frozen_string_literal: true

require_relative "peer_mailbox"

module Samagotchi
  # The peers a loaded bundle declared (chi.peer NAME), in this worker's
  # process: the one answer to "is this a peer's message", which decides
  # that a mailbox message becomes a peer's note and may wake chi
  # (WorkerInbound#absorb_mail). The CLI and chi web decide no behaviour:
  # for them "paired" is a link.json (PeerMailbox). A name no loaded bundle
  # declared gets a refused receipt (undeclared). Uninstalling the bundle
  # ends it. See docs/internals/peers.md.
  class PeerRegistry
    def initialize
      @bundles = {}
      @generation = 0
      @lock = Mutex.new
    end

    # Checks +name+ before a plugin's registrations commit.
    # @return [String] +name+
    # @raise [ArgumentError]
    def check!(name, bundle:)
      name = name.to_s
      bundle = bundle.to_s
      validate_name!(name)

      taken = @lock.synchronize { @bundles[name] }
      raise ArgumentError, "peer #{name} is already declared (#{taken})" if taken && taken != bundle

      name
    end

    # Declares peer +name+ (+bundle+: who declared it).
    # @raise [ArgumentError]
    def declare(name, bundle:)
      name = name.to_s.dup.freeze
      bundle = bundle.to_s.dup.freeze
      validate_name!(name)
      @lock.synchronize do
        taken = @bundles[name]
        raise ArgumentError, "peer #{name} is already declared (#{taken})" if taken && taken != bundle
        next if taken == bundle

        @bundles[name] = bundle
        @generation += 1
      end
      nil
    end

    # Replace one bundle's names in one locked step. Kept names stay present
    # throughout the swap, so a mail reader never refuses them in between.
    # @return [Array<String>] the bundle's previous names
    # @raise [ArgumentError]
    def swap_bundle(bundle, names)
      bundle = bundle.to_s.dup.freeze
      names = Array(names).map { |name| name.to_s.dup.freeze }
      names.each { |name| validate_name!(name) }

      @lock.synchronize do
        names.each do |name|
          taken = @bundles[name]
          raise ArgumentError, "peer #{name} is already declared (#{taken})" if taken && taken != bundle
        end

        previous = @bundles.filter_map { |name, owner| name if owner == bundle }
        replacement = @bundles.reject { |name, owner| owner == bundle && !names.include?(name) }
        names.each { |name| replacement[name] = bundle }
        return previous if replacement == @bundles

        @bundles = replacement
        @generation += 1
        previous
      end
    end

    # Undo #swap_bundle with the names it returned.
    # @return [Array<String>] the names replaced by this restore
    def restore_bundle(bundle, names) = swap_bundle(bundle, names)

    def declared?(name) = @lock.synchronize { @bundles.key?(name.to_s) }

    def names = @lock.synchronize { @bundles.keys }

    def bundle_names(bundle) = @lock.synchronize { @bundles.filter_map { |name, owner| name if owner == bundle.to_s } }

    def generation = @lock.synchronize { @generation }

    private

    def validate_name!(name)
      raise ArgumentError, "peer: #{PeerMailbox.name_problem(name)}" unless PeerMailbox.valid_name?(name)
    end
  end
end
