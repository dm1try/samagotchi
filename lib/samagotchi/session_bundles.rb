# frozen_string_literal: true

require_relative "bundle_manifest"
require_relative "config"
require_relative "installed_bundles"
require_relative "muted_memories"

module Samagotchi
  # The installed bundles that are out of one session (bundles on demand):
  # config.yml's `bundle: {on_demand: [btw]}` names what a new session
  # starts without, and the session saves those names (Session#bundles_out).
  # Out: the plugin isn't loaded, its memories are in no prompt and can't be
  # read, and the pages show nothing of it in that session. `/bundle NAME`
  # brings one in (Engine#reload_plugin), for good.
  #
  # One object answers "is NAME out?" for one session (.of): the plugin
  # loader, the memory mutes and chi web's readers ask it. The disk is read
  # once, when it is built. A saved name is not out when its bundle is no
  # longer installed or must always load (.must_load).
  class SessionBundles
    # The plugin code that keeps a bundle in every session, looked for in
    # its files as text (never evaluated): what it says of the bundle.
    ALWAYS_IN_CODE = {
      # A guard: a session without it would only look guarded.
      /\bfail_closed\b/ => "it has a fail-closed hook",
      # The page an invited person sees is the bundle's.
      /\.audience\b(?![_?!])/ => "it draws what invited people see, which must be there from a session's start",
      # Tools::ToolIndex declares find_tools once, at the start.
      /\.tool_source\b(?![_?!])/ => "it brings its tools at a session's start, so it must be there from then"
    }.freeze
    CACHE_LIMIT = 256
    @code_cache = {}
    @code_lock = Mutex.new

    # A --bundle NAME that names no installed bundle.
    class Unknown < ArgumentError; end

    # @param session [Session, nil]
    # @return [SessionBundles] what is out of +session+ now
    def self.of(session) = new(session&.bundles_out)

    # What a new session with nothing named starts without: config.yml's
    # names, less those that can't be out (.refusal).
    # @param named [Array<String>] bundles the session's start names
    #   (--bundle, --set BUNDLE.KEY, its toolkit's): in it
    # @return [Array<String>]
    def self.configured(named: [])
      (ConfigFile.bundles_on_demand - named).select { |name| refusal(name).nil? }
    end

    # The saved list for a new session whose start names +bundles+
    # (--bundle) or sets their +settings+; nil when it names none or config
    # lists nothing (the list is config's then: SessionSetup#bundles_out).
    # @param settings [SessionConfig::Settings, nil]
    # @return [Array<String>, nil]
    def self.requested(bundles, settings)
      named = split(bundles) | (settings ? settings.bundles.keys.map(&:to_s) : [])
      return nil if named.empty? || ConfigFile.bundles_on_demand.empty?

      configured(named: named)
    end

    # --bundle's names as given (comma lists too), each once.
    def self.split(names) = Array(names).flat_map { |raw| raw.to_s.split(",") }.map(&:strip).reject(&:empty?).uniq

    # @param names [Array<String>] --bundle's
    # @return [Array<String>] .split's
    # @raise [Unknown] naming the first that isn't installed
    def self.check!(names)
      split(names).each do |name|
        next if name.match?(BundleManifest::BUNDLE_NAME) && InstalledBundles.standing(name)

        raise Unknown, "no bundle named #{name} is installed"
      end
    end

    # One line per name of config.yml's list that can't be out, for the
    # Engine's config warnings (Engine#warn_bundle_settings).
    # @return [Array<String>]
    def self.config_warnings
      ConfigFile.bundles_on_demand.filter_map do |name|
        why = refusal(name)
        "config.yml bundle.on_demand: #{name}: #{why}" if why
      end
    end

    # Why +name+ can't be out of a session, nil when it can.
    # @return [String, nil]
    def self.refusal(name)
      standing = name.match?(BundleManifest::BUNDLE_NAME) ? InstalledBundles.standing(name) : nil
      return "no bundle with that name is installed" unless standing
      return "it has no plugin, so there is nothing to load on demand; it stays in every session" unless standing.unreadable? || standing.record.plugin

      why = must_load(standing)
      "#{why}, so it is always loaded" if why
    end

    # Why +standing+'s bundle loads whatever a session's list says, nil when
    # it need not. In doubt it loads: a bundle chi can't check may be a
    # guard, and one chi can't use is announced as it always is.
    # @param standing [InstalledBundles::Standing]
    # @return [String, nil]
    def self.must_load(standing)
      return standing.refusal.text unless standing.usable?

      manifest = standing.record.manifest
      return "it guards the session (guard: true)" if manifest.guard
      return "its plugin is required (required: true)" if manifest.plugin_required
      return "chi can't check its installed manifest (chi bundle install #{standing.name} again)" unless manifest.origin == :kept

      always_in_code(standing)
    end

    # The first ALWAYS_IN_CODE reason in the installed plugin's files, kept
    # by their stats. A file that doesn't read says nothing: the load does.
    def self.always_in_code(standing)
      paths = InstalledBundles::Dir.new(name: standing.name).plugin_files(standing.record).map(&:last)
      key = paths.map { |path| [path, code_stat(path)] }
      cached = @code_lock.synchronize { @code_cache[key] }
      return cached.first if cached

      why = paths.lazy.filter_map { |path| reason_in(path) }.first
      @code_lock.synchronize do
        @code_cache.clear if @code_cache.size >= CACHE_LIMIT
        @code_cache[key] = [why].freeze
      end
      why
    end

    def self.code_stat(path)
      stat = File.stat(path)
      [stat.mtime.to_r, stat.size, stat.ino]
    rescue SystemCallError
      nil
    end

    def self.reason_in(path)
      File.binread(path).force_encoding(Encoding::UTF_8).scrub("?").each_line do |line|
        next if line.match?(/\A\s*#/)

        ALWAYS_IN_CODE.each { |pattern, why| return why if line.match?(pattern) }
      end
      nil
    rescue SystemCallError
      nil
    end
    private_class_method :always_in_code, :code_stat, :reason_in

    # @param names [Array<String>, nil] a session's saved list
    def initialize(names)
      @standings = Array(names).uniq.filter_map do |name|
        standing = InstalledBundles.standing(name)
        [name, standing] if standing&.record&.plugin && self.class.must_load(standing).nil?
      end.to_h.freeze
      read_memories
    end

    # @return [Array<String>] the bundles that are out, sorted
    def out = @standings.keys.sort

    def out?(name) = @standings.key?(name.to_s)

    def none? = @standings.empty?

    # The end of a line about a name the session doesn't know, which may be
    # an out bundle's.
    # @return [String] "" with none out
    def hint
      none? ? "" : ". Out of this session: #{out.join(", ")} (/bundle NAME loads one, --bundle NAME starts a session with it)"
    end

    # +name+ is in the session from now on. One frozen Hash is swapped for
    # another: a reader on another thread sees one whole list.
    # @return [Boolean] whether it was out
    def bring_in(name)
      return false unless out?(name)

      @standings = @standings.except(name.to_s).freeze
      read_memories
      true
    end

    # The names (MutedMemories.normalize) of the memories that go out with
    # their bundles: what the out ones installed, less what a bundle in the
    # session installed too. A session that mutes nothing gets [].
    # @return [Array<String>] frozen
    def memory_names = @memories.keys.freeze

    # The out bundle that installed memory +name+, nil for any other.
    # @return [String, nil]
    def memory_owner(name) = @memory_owners[MutedMemories.normalize(name)&.downcase]

    # The command words (/btw) that stand for the out bundles: each one's
    # name and what its buttons run (message_actions:).
    # @return [Hash{String => String}] "/word" => bundle
    def command_words
      out.each_with_object({}) do |name, words|
        actions = @standings.fetch(name).record.manifest.message_actions
        ["/#{name}", *actions.map(&:command_name)].each do |word|
          words[word] ||= name
        end
      end
    end

    private

    def read_memories
      found = @standings.each_with_object({}) do |(name, standing), owners|
        memory_keys(standing.record).each { |key| owners[key] ||= name }
      end
      unless found.empty?
        InstalledBundles.standings do |standing|
          next if @standings.key?(standing.name) || standing.unreadable?

          memory_keys(standing.record).each { |key| found.delete(key) }
        end
      end
      @memory_owners = found.transform_keys(&:downcase).freeze
      @memories = found.freeze
    end

    def memory_keys(record)
      record.files.keys.select { |file| file.end_with?(".md") }.filter_map { |file| MutedMemories.normalize(file) }
    end
  end
end
