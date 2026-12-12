# frozen_string_literal: true

require_relative "../log"
require_relative "../toolkit"

module Samagotchi
  module Plugin
    # The system-prompt text plugins add (chi.prompt_section): one per
    # (bundle, name), each a block given the plugin's Context that returns
    # a String or nil (no section). SystemPrompt runs them inside a build
    # only (lazy, once per build key until a reset), never per request, on
    # whatever thread builds: a block must be quick and thread-safe.
    #
    # Prompt-cache contract (docs/internals/prompt-caching.md): sections go
    # sorted by (bundle, name), so the text is the same for the same
    # inputs. A block that raises, returns something other than a String
    # or nil, or text over MAX characters keeps the section's last good
    # text for this session (a skip on a transient error would break the
    # cache twice), with one warn; with no good text yet the section's seed
    # (the text a reload read for it: #swap_bundle), else it is left out.
    # That first failure of a section still registered also calls +failed:+
    # (plan K1b: the Engine marks the section's version failed and tells
    # the user, as a hook's failure does).
    #
    # A reload (Plugin::Reload, Plugin::Swap) reads a bundle's texts with
    # .strict and #peek, which write nothing, and switches its sections with
    # #swap_bundle (undone by #restore_bundle).
    class PromptSections
      # As a kit prompt's (Toolkit::PROMPT_MAX): a cached prefix, not a document.
      MAX = Toolkit::PROMPT_MAX
      NAME = /\A[a-z][a-z0-9_-]{0,31}\z/

      # +seed+: the text a reload's strict read gave (#swap_bundle), kept
      # when the block fails and the session has no last good text; nil for
      # a section loaded at the start. +version+: the code hash of the load
      # that added it (Api's), nil when unknown (a test kit's).
      Section = Data.define(:bundle, :name, :block, :context, :seed, :version) do
        def initialize(bundle:, name:, block:, context:, seed: nil, version: nil) = super
      end

      # Why a block's text can't be used (.strict): its words, as the log's.
      Problem = Data.define(:message) do
        def to_s = message
      end

      # A section as one build holds it.
      Built = Data.define(:bundle, :name, :text) do
        # "From <bundle> (<name>):\n<text>", as the prompt has it.
        def prompt_text = "From #{bundle} (#{name}):\n#{text}"

        # /stats' record (Engine#stats_snapshot's prompt_sections).
        def to_stats = { bundle: bundle, name: name }
      end

      # @param failed [#call, nil] (bundle, name, version, problem) at a
      #   section's first failure for a session and problem (#keep_last_good),
      #   called with the lock free; nil: none
      def initialize(failed: nil)
        @failed = failed
        @sections = []
        @mutex = Mutex.new
        # [session id, bundle, name] => the last good text (nil: none)
        @last_good = {}
        @warned = Set.new
      end

      # @raise [ArgumentError] a (bundle, name) already added
      def add(bundle:, name:, context:, version: nil, &block)
        @mutex.synchronize do
          if @sections.any? { |section| section.bundle == bundle && section.name == name }
            raise ArgumentError, "prompt section #{name} is registered twice (bundle #{bundle})"
          end

          @sections << Section.new(bundle: bundle.to_s, name: name.to_s, block: block, context: context, version: version)
          @sections.sort_by! { |section| [section.bundle, section.name] }
        end
        nil
      end

      # @return [Boolean]
      def any? = @mutex.synchronize { @sections.any? }

      # Whether +bundle+ already has a section +name+.
      def registered?(bundle, name)
        @mutex.synchronize { @sections.any? { |section| section.bundle == bundle.to_s && section.name == name.to_s } }
      end

      # The names +bundle+ registered, in prompt order (what it registered, for
      # Testing::Install and chi bundle check).
      # @return [Array<String>]
      def names(bundle)
        @mutex.synchronize { @sections.select { |section| section.bundle == bundle.to_s }.map(&:name) }
      end

      # Run every block for +session_id+ and keep what they gave.
      # @param session_id [String, nil] whose last good text a failure keeps
      # @return [Array<Built>] in prompt order, the sections with text
      def render(session_id)
        sections = @mutex.synchronize { @sections.dup }
        sections.filter_map do |section|
          text = evaluate(section, session_id)
          Built.new(bundle: section.bundle, name: section.name, text: text) if text
        end
      end

      # The prompt text of +built+ (#render), nil without any.
      # @param built [Array<Built>]
      # @return [String, nil]
      def self.text(built)
        built.empty? ? nil : built.map(&:prompt_text).join("\n\n")
      end

      # One block called once, writing nothing: the stripped text, nil for
      # none (nil or empty), or a Problem (a raise of any class but a
      # SignalException, as Reload#build rescues: a block's exit or
      # NotImplementedError must not end the command; a value that is not a
      # String; text over MAX).
      # @return [String, nil, Problem]
      def self.strict(block, context)
        value = block.call(context)
        problem = problem_of(value)
        return Problem.new(message: problem) if problem
        return nil if value.nil?

        text = value.strip.freeze
        text.empty? ? nil : text
      rescue Exception => e # rubocop:disable Lint/RescueException -- a block's raise is the reload's answer, never its end
        raise if e.is_a?(SignalException)

        Problem.new(message: "#{e.class}: #{e.message.lines.first.to_s.strip}")
      end

      # Why +value+ can't be a section's text, nil when it can.
      def self.problem_of(value)
        return nil if value.nil?
        return "returned #{value.class}, not a String or nil" unless value.is_a?(String)

        "is over #{MAX} characters" if value.strip.length > MAX
      end

      # What each of +bundle+'s running sections gives now (.strict), writing
      # nothing: no last good text, no warn. A block that gives no text now
      # counts with the text the last build kept for it (its last good text
      # in any session, else its seed): the built prompt may still carry it,
      # so dropping that section must ask and rebuild, while a new version
      # giving that text again stays equal. A Problem stays a Problem. Not
      # covered: a block whose text drifted since the last build (T1 built,
      # T2 now) and a code-only edit giving T2 reads as equal, and the prompt
      # keeps T1 until its next rebuild, as without a reload.
      # @return [Hash{String => String, nil, Problem}] by name, in prompt order
      def peek(bundle)
        sections = @mutex.synchronize { @sections.select { |section| section.bundle == bundle.to_s } }
        sections.to_h do |section|
          text = PromptSections.strict(section.block, section.context)
          [section.name, text.nil? ? kept_text(section) : text]
        end
      end

      # A reload's switch: +bundle+'s sections out and +entries+ ({name:,
      # block:, context:, seed:, version:}) in, sorted as #add sorts, in one locked
      # step; the bundle's last good texts and warn marks go with the old
      # sections (else a new block that fails would show the old version's
      # text: its seed stands in).
      # @return [Hash] what #restore_bundle puts back
      def swap_bundle(bundle, entries)
        bundle = bundle.to_s
        @mutex.synchronize do
          old = @sections.select { |section| section.bundle == bundle }
          @sections -= old
          entries.each do |item|
            @sections << Section.new(bundle: bundle, name: item[:name].to_s, block: item[:block], context: item[:context],
                                     seed: item[:seed], version: item[:version])
          end
          @sections.sort_by! { |section| [section.bundle, section.name] }
          last_good = @last_good.select { |key, _| key[1] == bundle }
          @last_good.delete_if { |key, _| key[1] == bundle }
          warned = @warned.select { |key| key[1] == bundle }
          @warned.subtract(warned)
          { sections: old, last_good: last_good, warned: warned }
        end
      end

      # The undo of #swap_bundle: +bundle+'s sections, last good texts and
      # warn marks as they were.
      # @param old [Hash] what #swap_bundle returned
      def restore_bundle(bundle, old)
        bundle = bundle.to_s
        @mutex.synchronize do
          @sections.reject! { |section| section.bundle == bundle }
          @sections.concat(old[:sections])
          @sections.sort_by! { |section| [section.bundle, section.name] }
          @last_good.delete_if { |key, _| key[1] == bundle }
          @last_good.merge!(old[:last_good])
          @warned.delete_if { |key| key[1] == bundle }
          @warned.merge(old[:warned])
        end
        nil
      end

      private

      # A last good text and a warn mark are written only for a section that
      # is still registered (this very object): a build that ran a section a
      # reload swapped out meanwhile writes nothing for the new one. Every
      # build runs on the worker loop today, as a reload does; this keeps it
      # right if a build ever moves to another thread. Not covered: such a
      # swapped-out section that fails mid-build reads the new version's
      # last good text (same key); no build runs beside a swap today.
      def evaluate(section, session_id)
        key = [session_id, section.bundle, section.name]
        value = section.block.call(section.context)
        problem = PromptSections.problem_of(value)
        if problem
          keep_last_good(section, key, problem)
        else
          text = value.nil? ? nil : value.strip.freeze
          text = nil if text && text.empty?
          @mutex.synchronize { @last_good[key] = text if registered_now?(section) }
          text
        end
      rescue Exception => e # rubocop:disable Lint/RescueException -- as .strict: a block's ScriptError or exit must not end the build
        raise if e.is_a?(SignalException)

        keep_last_good(section, key, "#{e.class}: #{e.message}")
      end

      # The text the last build kept for +section+ (its last good text in
      # any session; nil when that was "no section"), else its seed.
      def kept_text(section)
        @mutex.synchronize do
          kept = @last_good.select { |key, _| key[1] == section.bundle && key[2] == section.name }
          kept.empty? ? section.seed : kept.values.last
        end
      end

      # Under @mutex.
      def registered_now?(section) = @sections.any? { |item| item.equal?(section) }

      # One warn per section, session and problem; the last good text, else
      # the section's seed, or nil. "No last good text yet" (no key) is not
      # "the last good was no section" (a nil value). The warn of a section
      # still registered also calls +failed+ (#tell_failed); a swapped-out
      # one's only warns.
      def keep_last_good(section, key, problem)
        kept = @mutex.synchronize do
          registered = registered_now?(section)
          first = registered ? @warned.add?([*key, problem]) : true
          [@last_good.key?(key) ? @last_good[key] : section.seed, first, registered]
        end
        text, first, registered = kept
        if first
          Log.warn(:plugins, "prompt_section_failed", bundle: section.bundle, section: section.name,
                                                      error: problem.to_s[0, 200], kept: !text.nil?)
          tell_failed(section, problem) if registered
        end
        text
      end

      # +failed+ with the lock free (it may read this object). A raise in it
      # is logged and the build goes on: here, since a raise out of
      # keep_last_good would land in #evaluate's rescue as the block's own.
      def tell_failed(section, problem)
        @failed&.call(section.bundle, section.name, section.version, problem.to_s)
      rescue Exception => e # rubocop:disable Lint/RescueException -- as #evaluate: the build goes on
        raise if e.is_a?(SignalException)

        Log.warn(:plugins, "prompt_section_failed_tell_failed", bundle: section.bundle, section: section.name,
                                                                error: "#{e.class}: #{e.message}"[0, 200])
      end
    end
  end
end
