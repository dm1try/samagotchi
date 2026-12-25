# frozen_string_literal: true

module BundleReadiness
  # Where core names a bundle, read as text: a name built from parts, or in
  # CSS, is missed.
  class Names
    # The bundles whose name is a word of core's own; each stays anyway
    # (Report#stays), so their hits are not counted.
    CORE_WORDS = %w[core dev guardrails participants system].freeze

    # File::FNM globs where a bundle's quoted name means something else.
    FALSE_HITS = {
      # `chi mcp serve`, chi as an MCP server
      "mcp" => %w[bin/chi lib/samagotchi/mcp_command.rb lib/samagotchi/mcp_server/* lib/samagotchi/web/mcp_route.rb
                  lib/samagotchi/web/privileges.rb lib/samagotchi/session_access/contract.rb],
      # the interpreter
      "ruby" => %w[lib/samagotchi/home_command.rb lib/samagotchi/home_doctor.rb lib/samagotchi/chi_home.rb
                   lib/samagotchi/project_env.rb lib/samagotchi/guardrails/pair_command.rb],
      # `chi schedule`'s file and its key
      "schedules" => %w[lib/samagotchi/schedules.rb lib/samagotchi/schedules/* lib/samagotchi/schedule_command.rb
                        lib/samagotchi/schedule_display.rb lib/samagotchi/session_protection.rb
                        lib/samagotchi/session_access/remote_stop.rb],
      # a peer's own skills/ folder
      "skills" => %w[lib/samagotchi/plugin/peer.rb]
    }.freeze
    # It lists the bundles by design.
    BOUNDARY = "lib/samagotchi/testing/boundary.rb"

    # Specs that name a shipped folder only as data, and load nothing of it
    # (rerun_failures_spec's is in a made-up report of failures).
    DATA_SPECS = %w[spec/gem_contents_spec.rb spec/release/release_tools_spec.rb spec/samagotchi/memory_bundle/installer_spec.rb
                    spec/samagotchi/memory_bundle/source_spec.rb spec/script/rerun_failures_spec.rb].freeze
    # How a spec names a shipped bundle it loads ($1): lib/samagotchi/bundles/NAME,
    # whole or as File.join's parts; shipped_bundle("NAME"), Bundle.shipped("NAME");
    # File.join(shipped, "NAME").
    LOADED = %r{(?:samagotchi(?:/|["'],\s*["'])bundles(?:/|["'],\s*["'])|shipped(?:_bundle)?\(?\s*["']|(?:shipped|SHIPPED)\w*,\s*["'])([a-z][a-z0-9-]*)}

    WORD_LIST = /%w\[([^\]]*)\]/
    QUOTED = /(["'`])([a-z][a-z0-9-]*)\1/
    REQUIRED = /^\s*require(?:_relative)?\s*\(?\s*["']([^"']+)["']/

    def initialize(root:)
      @root = root
    end

    # @return [Array<String>, nil] the core files that name +bundle+, nil when not counted
    def core_files(bundle)
      return nil if CORE_WORDS.include?(bundle)

      false_hits = FALSE_HITS.fetch(bundle, [])
      quoted.select { |file, words| words.include?(bundle) && false_hits.none? { |glob| File.fnmatch?(glob, file) } }.keys
    end

    # @return [Array<String>] the core specs that load +bundle+
    def core_specs(bundle)
      @loads ||= spec_texts.transform_values { |text| text.scan(LOADED).flatten }
      @core_specs ||= (spec_texts.keys.grep(/_spec\.rb\z/) - DATA_SPECS).to_h { |file| [file, reached(file).flat_map { |read| @loads[read] }] }
      @core_specs.select { |_, bundles| bundles.include?(bundle) }.keys
    end

    private

    # {core file => the names quoted in its code}
    def quoted
      @quoted ||= (Dir.glob("lib/**/*.rb", base: @root).reject { |file| file.start_with?("lib/samagotchi/bundles/") || file == BOUNDARY } +
                   Dir.glob(["bin/chi", "lib/samagotchi/web/public/*.js"], base: @root)).sort.to_h do |file|
        text = code(file)
        [file, text.scan(QUOTED).map(&:last) | text.scan(WORD_LIST).flat_map { |words,| words.split }]
      end
    end

    # The spec files and their support, fixtures aside.
    def spec_texts
      @spec_texts ||= Dir.glob("spec/**/*.rb", base: @root).reject { |file| file.start_with?("spec/fixtures/") }.sort.to_h { |file| [file, code(file)] }
    end

    # +file+ and the spec files it requires, their requires followed. Not
    # spec_helper's: every spec has those.
    def reached(file, seen = [])
      return seen if seen.include?(file) || !spec_texts.key?(file) || file == "spec/spec_helper.rb"

      seen << file
      spec_texts[file].scan(REQUIRED).flatten.each do |required|
        beside = File.expand_path(required, "/#{File.dirname(file)}").delete_prefix("/")
        [beside, "spec/#{required}"].each { |path| reached("#{path.delete_suffix(".rb")}.rb", seen) }
      end
      seen
    end

    # A file's text without its comments: whole lines, and what follows code
    # after a space (a string holding " # " is cut there too).
    def code(file)
      text = File.read(File.join(@root, file), encoding: "UTF-8").scrub
      return text.gsub(%r{^\s*(?://|/?\*).*$|\s//\s.*$}, "") if file.end_with?(".js")

      text.gsub(/^\s*#.*$|\s#\s.*$/, "")
    end
  end
end
