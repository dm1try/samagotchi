# frozen_string_literal: true

require "did_you_mean"
require_relative "params"

module Samagotchi
  module Commands
    # The slash (and bang) commands a session knows, in lookup order: the
    # built-ins SessionCommands registers, and later the ones bundles add.
    #
    # An entry the UI runs itself (/stats, /exit, …) is +local+: it is listed
    # for Tab completion and help, and #lookup never returns it.
    class Registry
      # What a line does while a turn runs: runs now on its own thread
      # (:anytime), runs after the turn ends (:queue), or is refused
      # (:refuse, "busy").
      MID_TURN = %i[anytime queue refuse].freeze

      # A plugin's pill in the web's selection bar (chi.annotation,
      # docs/plugins.md): it prepares +line+ (a command line of its entry)
      # and +template+ filled from the selection, and fills the composer
      # with it, or sends it at once (+sends+).
      Annotation = Data.define(:label, :line, :template, :sends) do
        # As a listing names it ({label:, line:, template:, send:}).
        def to_h = { label: label, line: line, template: template, send: sends }
      end

      # @!attribute id [Symbol] the entry's key (:model, :rollback, …)
      # @!attribute name [String] "/model", "!rollback", …
      # @!attribute mid_turn [Symbol, #call] what a line of it does while a
      #   turn runs (MID_TURN): a symbol, or a lambda line (stripped) → one
      # @!attribute local [Boolean] the UI runs it; completion and help only
      # @!attribute uis [Array<Symbol>, nil] a local entry's UIs (:attached,
      #   :web) for completion and /help; nil means every UI (for a local
      #   entry, the terminal)
      # @!attribute match [#call] line (stripped) → whether it is this command
      # @!attribute handler [Proc, nil] runs it; SessionCommands instance_execs
      #   a built-in's with the line, and calls a bundle's with the text
      #   after the name
      # @!attribute source [String] "core", or the bundle that added it
      # @!attribute annotations [Array<Annotation>] its selection-bar pills
      #   (a bundle's command; empty for the rest)
      # @!attribute private_args [Boolean, Regexp] its words are kept out of
      #   sight (/callback's one-time code: QueuedCommand.mint's hidden
      #   form); a Regexp: only a line it matches (/edits apply's JSON)
      # @!attribute private_command [Boolean] it answers only the screen that
      #   asked (chi.command private: true): it runs only through a held POST
      #   /command (or a one-shot's own process), never as a message
      # @!attribute params [Params, nil] its declared fields (chi.command
      #   params:): its handler gets values, not the text
      # @!attribute fallback [String, nil] a stand-in for a bundle's command
      #   (core's): the words every line of it answers, refused or run. A
      #   bundle's command of its name takes its place (#register,
      #   .from_listing), and no list shows it (#listing, #completions, /help)
      # @!attribute out [String, nil] a fallback's bundle that is out of the
      #   session (SessionBundles): listed, so a UI says how to load it, in
      #   no completion nor /help; #drop_out takes it away
      Entry = Struct.new(:id, :name, :description, :mid_turn, :local, :uis, :match, :handler, :source, :annotations,
                         :private_args, :private_command, :params, :fallback, :out, keyword_init: true) do
        def match?(text) = match.call(text)

        # Whether every line of it runs at once, a turn running or not (D8).
        def anytime = mid_turn == :anytime

        # @param text [String] a line of it, stripped
        # @return [Symbol] one of MID_TURN
        def mid_turn_for(text) = mid_turn.respond_to?(:call) ? mid_turn.call(text) : mid_turn

        # How a listing names #mid_turn: "depends" when it is the line's.
        def mid_turn_label = mid_turn.respond_to?(:call) ? "depends" : mid_turn.to_s
        def slash? = name.start_with?("/")
        def in_ui?(ui) = uis.nil? || uis.include?(ui)
      end

      # The list is copy-on-write: a change builds a new frozen Array under
      # the lock and swaps it in, so a reader on another thread (a Bridge
      # request's #lookup) sees one whole list, before or after.
      # @param entries [Array<Entry>] taken as they are, in order (.from_listing)
      def initialize(entries: [])
        @lock = Mutex.new
        @entries = [].freeze
        @fallbacks = {}.freeze
        entries.each { |entry| add(entry) }
      end

      # The names core ever held as a fallback (Entry#fallback), kept after a
      # bundle's command took one's place: a test bundle may not take one
      # (Plugin::Reload), and #swap_source puts one back when no command
      # holds its name any more. Not an out bundle's word (Entry#out), which
      # any bundle's command may take.
      # @return [Array<String>] frozen
      def fallback_names = @fallbacks.reject { |_, entry| entry.out }.keys.freeze

      # A UI without an Engine (attached) learns the session's commands from
      # its snapshot (#listing): +base+'s entries as they are (their match
      # and ids), then each listed one +base+ lacks, matched by its name
      # (a bundle's command; the worker runs it). A listed bundle's command
      # takes the place of +base+'s fallback of its name; a listed core one
      # never does (an older worker's own entry, which this UI can't run).
      # @param listing [Array<Hash>] #listing, with String or Symbol keys
      # @return [Registry]
      def self.from_listing(listing, base:)
        registry = new(entries: base.entries)
        known = base.entries.reject(&:fallback).map(&:name)
        Array(listing).each do |item|
          item = item.transform_keys(&:to_sym)
          name = item[:name].to_s
          next if name.empty? || known.include?(name)
          next if (item[:source] || "core") == "core" && base.entries.any? { |entry| entry.name == name }

          known << name
          private_command = item[:private] == true
          out = item[:out]&.to_s
          registry.register(name, item[:description].to_s, fallback: (item[:description].to_s if out), out: out, mid_turn: listed_mid_turn(item), local: item[:local] == true,
                                                           uis: item[:uis]&.map(&:to_sym), source: item[:source] || "core",
                                                           private_command: private_command,
                                                           params: Params.from_listing(item[:params]))
        end
        registry
      end

      # A listed entry's #mid_turn: its mid_turn, else (an older worker's
      # listing) its anytime. "depends" (a line's own, which only the
      # worker's entry knows) and anything unknown are :refuse: the UI
      # sends the line and the worker decides.
      def self.listed_mid_turn(item)
        label = item[:mid_turn]&.to_sym
        return label if MID_TURN.include?(label)
        return :refuse if label

        item[:anytime] == true ? :anytime : :refuse
      end
      private_class_method :listed_mid_turn

      # A name is taken once, with one exception: core may give a name two
      # entries, one the UIs run (local) and one the session runs, each with
      # its own match (/recap shows in a UI, /recap off runs in the worker).
      # #listing then has the name twice, /help and Tab once.
      # @param anytime [Boolean] mid_turn: :anytime (a bundle's command)
      # @param mid_turn [Symbol, #call, nil] see Entry; nil takes +anytime+
      # @param match [#call, nil] the default matches the name alone or the
      #   name, any whitespace (a newline too) and arguments; a private
      #   command's in any case (/Share Alex is /share, never a model turn)
      # @param annotations [Array<Annotation>] see Entry
      # A bundle's command takes the place of core's fallback of its name.
      # @param private_command [Boolean] see Entry; its words are hidden too
      # @param params [Params, nil] see Entry
      # @param fallback [String, nil] see Entry (core's only)
      # @param out [String, nil] see Entry (a fallback's only)
      # @return [Entry]
      def register(name, description, id: nil, anytime: false, mid_turn: nil, local: false, uis: nil, match: nil,
                   source: "core", annotations: [], private_args: false, private_command: false, params: nil,
                   fallback: nil, out: nil, &handler)
        entry = build(name, description, id: id, anytime: anytime, mid_turn: mid_turn, local: local, uis: uis, match: match,
                                         source: source, annotations: annotations, private_args: private_args,
                                         private_command: private_command, params: params, fallback: fallback, out: out, &handler)
        @lock.synchronize do
          kept = source == "core" ? @entries : @entries.reject { |item| item.name == name && item.fallback }
          raise ArgumentError, "command #{name} is already registered" unless name_free?(kept, name, local: local, source: source)

          @entries = (kept + [entry]).freeze
          note_fallback(entry)
        end
        entry
      end

      # The Entry #register would add, not added: what a plugin's reload
      # build hands #swap_source. Same keywords as #register.
      # @return [Entry]
      def build(name, description, id: nil, anytime: false, mid_turn: nil, local: false, uis: nil, match: nil,
                source: "core", annotations: [], private_args: false, private_command: false, params: nil,
                fallback: nil, out: nil, &handler)
        Entry.new(id: id || name.delete_prefix("/").to_sym, name: name, description: description,
                  mid_turn: mid_turn || (anytime ? :anytime : :refuse), local: local, uis: uis, match: match || default_match(name, any_case: private_command),
                  handler: handler, source: source, annotations: annotations.dup.freeze,
                  private_args: if private_args.is_a?(Regexp) && !private_command
                                  private_args
                                else
                                  (private_args || private_command ? true : false)
                                end,
                  private_command: private_command ? true : false, params: params, fallback: fallback, out: out)
      end

      # Make +source+'s commands +entries+ in one locked step: they take the
      # place of the source's first old entry (lookup is first match wins,
      # so a bundle's commands keep their place), or go last when it had
      # none; core's fallback of a new entry's name goes, as with #register,
      # and one whose name no command holds now comes back (#with_fallbacks).
      # A name another source holds raises, and nothing changed.
      # @param source [String] a bundle (never "core")
      # @param entries [Array<Entry>] #build's, of +source+
      # @return [Array<Array(Integer, Entry)>] what it removed, [index, entry]
      #   in the old list's order (#restore_source puts them back)
      def swap_source(source, entries)
        raise ArgumentError, "core's commands don't swap" if source == "core"

        names = entries.map(&:name)
        @lock.synchronize do
          removed = []
          kept = []
          at = nil
          @entries.each_with_index do |entry, index|
            if entry.source == source || (entry.fallback && names.include?(entry.name))
              at ||= kept.size if entry.source == source
              removed << [index, entry]
            else
              kept << entry
            end
          end
          entries.each do |entry|
            taken = kept.find { |item| item.name == entry.name }
            raise ArgumentError, "command #{entry.name} is already registered (#{taken.source})" if taken
          end
          at ||= kept.size
          @entries = with_fallbacks(kept[0...at] + entries + kept[at..])
          removed
        end
      end

      # Undo a #swap_source: +source+'s entries now go, and +removed+ goes
      # back at its indexes, so the list is the one before the swap.
      # @param removed [Array<Array(Integer, Entry)>] #swap_source's
      # @return [void]
      def restore_source(source, removed)
        @lock.synchronize do
          list = @entries.reject { |entry| entry.source == source }
          removed.sort_by(&:first).each { |index, entry| list.insert(index, entry) }
          @entries = with_fallbacks(list)
        end
        nil
      end

      # +bundle+ is in the session: its stand-ins (Entry#out) go for good.
      # @return [void]
      def drop_out(bundle)
        @lock.synchronize do
          @fallbacks = @fallbacks.reject { |_, entry| entry.out == bundle }.freeze
          @entries = @entries.reject { |entry| entry.out == bundle }.freeze
        end
        nil
      end

      # @return [Array<String>] the bundles that are out of the session (Entry#out)
      def out_bundles = @entries.filter_map(&:out).uniq.sort

      # @return [Entry, nil] the first entry the session runs that matches +line+
      def lookup(line)
        text = line.to_s.strip
        @entries.find { |entry| !entry.local && entry.match?(text) }
      end

      def command?(line) = !lookup(line).nil?

      # Whether +line+'s command keeps its arguments out of sight
      # (QueuedCommand.mint's private_args: /callback's address).
      def private_args?(line)
        hidden = lookup(line)&.private_args
        hidden.is_a?(Regexp) ? line.to_s.strip.match?(hidden) : hidden == true
      end

      # Whether +line+'s command answers only the screen that asked
      # (chi.command private: true): asked first at every place a message
      # comes in, which refuses it for every sender (never a model turn).
      def private_command?(line) = lookup(line)&.private_command == true

      # The words +line+'s fallback answers (Entry#fallback), nil for any
      # other line: a refusal of it says them, not a private command's.
      def fallback_words(line) = lookup(line)&.fallback

      # +line+'s command's name alone ("/share"), for a refusal or a log
      # line that must not carry its words; nil for no command.
      def command_name(line) = lookup(line)&.name

      # Whether every line of +line+'s command runs at once, a turn running
      # or not (D8). A line whose #mid_turn is :anytime but whose command's
      # isn't always (/model) runs at once only while a turn runs.
      def anytime?(line) = lookup(line)&.anytime == true

      # What +line+ does while a turn runs (MID_TURN); :refuse for a line
      # no command answers.
      # @return [Symbol]
      def mid_turn(line)
        text = line.to_s.strip
        lookup(text)&.mid_turn_for(text) || :refuse
      end

      # A line that is one word: a slash and a name, no spaces, no second
      # slash. `/modle` is one; `/foo bar` and `/usr/bin/env` are not (they
      # are prompts).
      UNKNOWN_COMMAND_WORD = %r{\A/[A-Za-z][A-Za-z0-9_-]*\z}

      # Whether +line+ is a command word no command answers: a typo like
      # `/modle`, which a UI must not send to the model as a prompt.
      def unknown_command_word?(line)
        text = line.to_s.strip
        return false unless UNKNOWN_COMMAND_WORD.match?(text)

        lookup(text).nil? && lookup_local(text).nil?
      end

      # What a UI shows for an unknown command word, or nil when +line+ is
      # not one: `Unknown command /modle. Did you mean /model? /help lists
      # the commands.` The "Did you mean" part needs a close name among the
      # entries (DidYouMean::SpellChecker). It may be an out bundle's word,
      # which chi doesn't know: those are named last.
      def unknown_command_hint(line)
        return nil unless unknown_command_word?(line)

        text = line.to_s.strip
        close = DidYouMean::SpellChecker.new(dictionary: @entries.map(&:name)).correct(text).first
        out = out_bundles
        "Unknown command #{text}. #{"Did you mean #{close}? " if close}/help lists the commands." \
          "#{" Out of this session: #{out.join(", ")} (/bundle NAME loads one)." unless out.empty?}"
      end

      # @return [Entry, nil] the first entry the UI runs itself (local) that
      #   matches +line+, whatever its uis (a UI answers the others' too,
      #   with a note)
      def lookup_local(line)
        text = line.to_s.strip
        @entries.find { |entry| entry.local && entry.match?(text) }
      end

      # @return [Array<Entry>] every entry, in registration order
      def entries = @entries.dup

      # What a snapshot tells a UI without an Engine (see .from_listing).
      # @return [Array<Hash>] {name:, description:, anytime:, mid_turn:,
      #   local:, uis:, source:} per entry, in registration order; anytime
      #   is true only when every line is (mid_turn "anytime"). An entry
      #   with annotations adds annotations: [Annotation#to_h] (the web's
      #   selection bar; other UIs ignore the key); a private one private:
      #   true; one with
      #   fields params: [Params::Field#to_h]. A fallback is left out, but
      #   an out bundle's is in, with out: its bundle (Entry#out).
      def listing
        @entries.reject { |entry| entry.fallback && !entry.out }.map do |entry|
          item = { name: entry.name, description: entry.description, anytime: entry.anytime,
                   mid_turn: entry.mid_turn_label, local: entry.local ? true : false, uis: entry.uis&.map(&:to_s), source: entry.source }
          item[:annotations] = entry.annotations.map(&:to_h) if entry.annotations&.any?
          item[:private] = true if entry.private_command
          item[:params] = entry.params.listing if entry.params
          item[:out] = entry.out if entry.out
          item
        end
      end

      # @param ui [Symbol] :attached
      # @return [Array<String>] the /names Tab offers in +ui+, sorted
      def completions(ui)
        @entries.select { |entry| entry.slash? && entry.in_ui?(ui) && !entry.fallback }.map(&:name).uniq.sort
      end

      def freeze
        @lock.synchronize { super }
      end

      private

      def add(entry)
        @lock.synchronize do
          @entries = (@entries + [entry]).freeze
          note_fallback(entry)
        end
      end

      # Under the lock.
      def note_fallback(entry)
        @fallbacks = @fallbacks.merge(entry.name => entry).freeze if entry.fallback && !@fallbacks.key?(entry.name)
      end

      # Under the lock: +list+ with core's fallbacks as a swap leaves them,
      # frozen. One whose name a command holds goes (the swap's undo puts
      # back a command that had taken its place); one whose name no command
      # holds comes back, last (a bundle's command that had taken its place
      # left: a later version without it, an out, a start version via --back).
      # A UI's own entry (local) takes no fallback's place (/continue has both).
      def with_fallbacks(list)
        held = list.reject { |entry| entry.fallback || entry.local }.map(&:name)
        list = list.reject { |entry| entry.fallback && held.include?(entry.name) }
        names = list.map(&:name)
        (list + @fallbacks.values.reject { |entry| names.include?(entry.name) }).freeze
      end

      def name_free?(entries, name, local:, source:)
        taken = entries.select { |entry| entry.name == name }
        return true if taken.empty?

        source == "core" && taken.size == 1 && taken.first.source == "core" && !taken.first.local != !local
      end

      def default_match(name, any_case: false)
        after = Regexp.new("\\A#{Regexp.escape(name)}\\s", any_case ? Regexp::IGNORECASE : nil)
        return ->(text) { text.casecmp?(name) || after.match?(text) } if any_case

        ->(text) { text == name || after.match?(text) }
      end
    end
  end
end
