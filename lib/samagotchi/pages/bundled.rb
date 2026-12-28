# frozen_string_literal: true

require "yaml"
require_relative "../pages"
require_relative "../installed_bundles"
require_relative "../log"
require_relative "../paths"
require_relative "../degrade"

module Samagotchi
  module Pages
    # The pages installed bundles ship: a manifest's pages: names scripts/
    # files, each NAME.rb the page NAME (docs/pages.md, "Pages from a
    # bundle"). Read from the install records (InstalledBundles), so chi web
    # answers without loading a plugin. The first bundle by name wins a page
    # name; a bundle chi won't use (its record doesn't read, or it needs a
    # newer chi) ships none. The user's own NAME.rb shadows a bundle's page
    # (Pages.script_path), which is how a page is made one's own: copy the
    # bundle's script there and change it.
    #
    # Loaded only when no NAME.rb of the user's is there (Pages autoloads
    # it): installed_bundles.rb reaches the config, which a user's page run
    # never loads.
    module Bundled
      # One bundle page: its name, the bundle, the scripts/ file and its
      # installed path.
      Page = Data.define(:name, :bundle, :file, :path) do
        # Why chi won't run it: its file, or another .rb of the bundle's
        # scripts/ (the page may load it), is missing, unrecorded, or not as
        # installed (InstalledBundles::Dir#file_refusal's words). nil when it may.
        # @return [String, nil]
        def refusal
          recorded = InstalledBundles.standing(bundle)&.record&.scripts || {}
          dir = InstalledBundles::Dir.new(name: bundle)
          [file, *recorded.keys.grep(/\.rb\z/)].uniq.each do |script|
            refused = dir.file_refusal(:scripts, script, recorded[script])
            return refused.text if refused
          end
          nil
        end
      end

      # What .unread has logged in this process: [bundle, why] pairs.
      WARNED = Set.new
      WARNED_LOCK = Mutex.new

      module_function

      # @return [Array<Page>] by name
      def all
        taken = {}
        InstalledBundles.standings do |standing|
          next unless standing.usable?

          unread(standing.name, standing.record)
          scripts_dir = InstalledBundles::Dir.new(name: standing.name).scripts_dir
          standing.record.manifest.pages.each do |file|
            name = file.delete_suffix(".rb")
            taken[name] ||= Page.new(name: name, bundle: standing.name, file: file, path: File.join(scripts_dir, file))
          end
        end
        taken.values.sort_by(&:name)
      end

      # @return [Page, nil]
      def find(name) = all.find { |page| page.name == name }

      # pages: is read from the kept manifest.yml only (never mirrored in the
      # record): a kept file that is edited, stale or missing, or a pages:
      # that doesn't parse, ships no page. Said once per process per bundle
      # and why, when the kept file (as far as it reads) names pages.
      def unread(bundle, record)
        manifest = record.manifest
        why = manifest.problems["pages"] || (manifest.standing && names_pages?(record.kept_manifest_path) && manifest.standing.to_s)
        return unless why && WARNED_LOCK.synchronize { WARNED.add?([bundle, why]) }

        Log.warn(:web, "bundle_pages_unread", bundle: bundle, why: why,
                                              msg: "its kept manifest.yml isn't as installed: reinstall the bundle for its pages")
      end

      def names_pages?(path) = raw_manifest(path).key?("pages")

      # Why chi has no page NAME although a bundle does, and what to run
      # (Pages::Missing's message); nil when no bundle has it, and when
      # looking fails: the answer is then the plain "no page NAME".
      # @return [String, nil]
      def why_missing(name)
        Degrade.call(:web, "page_reason_unknown", page: name) { reason("#{name}.rb") }
      end

      def reason(file)
        bundle = holder(file)
        return nil unless bundle

        standing = InstalledBundles.standing(bundle)
        return "bundle #{bundle} isn't installed: chi bundle install #{bundle}" unless standing
        return "bundle #{bundle} has it, but #{standing.refusal.text}: #{update_step}" if standing.too_new?
        return "bundle #{bundle} has it, but chi can't use its installed manifest: chi bundle status #{bundle}" unless manifest_read?(standing)
        return nil if standing.record.manifest.pages.include?(file) # installed since the caller looked

        # A dev install's manifest is its source's (a link); an upgrade refuses it.
        if standing.record.dev
          manifest = File.join(Paths.tilde(standing.record.source), "manifest.yml")
          return "bundle #{bundle} has it, but this is a dev install, whose source doesn't list it: add #{file} to pages: in #{manifest}"
        end

        # chi bundle status has nothing to say of a copy that is only older.
        "bundle #{bundle} has it, but not in the installed version: chi bundle upgrade #{bundle}"
      end

      # The bundle whose manifest lists +file+: an installed one, else one chi
      # ships. The files are read raw: Manifest#pages is empty for a kept
      # manifest.yml that isn't as installed, which is a case to explain.
      # @return [String, nil]
      def holder(file)
        require_relative "../memory_bundle/source"
        shipped = MemoryBundle::SourceNormalizer::SHIPPED_DIR
        installed = InstalledBundles.each.map { |name, _| [name, InstalledBundles::Dir.new(name: name).kept_manifest_path] }
        ships = Dir.children(shipped).sort.map { |name| [name, File.join(shipped, name, "manifest.yml")] }
        [*installed, *ships].find { |_, path| Array(raw_manifest(path)["pages"]).include?(file) }&.first
      end

      # Whether pages: was read from the kept manifest.yml, as installed.
      def manifest_read?(standing)
        return false if standing.unreadable?

        manifest = standing.record.manifest
        manifest.origin == :kept && !manifest.problems.key?("pages")
      end

      def update_step
        require_relative "../this_chi"
        ThisChi.update_step
      end

      # A manifest.yml's keys as far as it reads, {} else.
      def raw_manifest(path)
        raw = YAML.safe_load_file(path)
        raw.is_a?(Hash) ? raw : {}
      rescue StandardError # degrade-ok: a file that is gone or doesn't read names no pages (the bundle's standing says why)
        {}
      end

      # Forget what was logged (specs).
      def reset_warnings! = WARNED_LOCK.synchronize { WARNED.clear }
    end
  end
end
