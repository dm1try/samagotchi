# frozen_string_literal: true

require "json"
require_relative "../bundle_manifest"
require_relative "../memory_bundle/installer"
require_relative "../page_command"
require_relative "../pages"
require_relative "../pages/launch"
require_relative "sandbox"

module Samagotchi
  module Testing
    # A bundle's pages, run as `chi page run` and chi web's Refresh run them:
    # the bundle at +dir+ is installed into the sandbox (as Install does it;
    # its plugin isn't loaded), and Samagotchi::Pages::Launch runs the
    # installed script in a process of its own.
    #
    #   run = Samagotchi::Testing::Pages.run("path/to/bundle", "report", params: { days: 14 })
    #   run.ok?, run.title, run.blocks, run.lines, run.error
    #
    # What the page reads is the sandbox's: its settings (sandbox.config), its
    # data folder (sandbox.data_dir), chi's own files (sandbox.state_dir).
    # Autoloaded by testing.rb: only a test that runs a page pays for it.
    module Pages
      # What chi keeps of a page (docs/pages.md, Limits).
      MAX_TEXT_BYTES = Samagotchi::Pages::MAX_TEXT_BYTES
      MAX_OUTPUT_BYTES = Samagotchi::Pages::MAX_OUTPUT_BYTES

      # A run and the page as stored after it. +blocks+ (Hashes, as stored)
      # and +title+ are the last good run's when this one failed; +error+ is
      # the failure's message (nil for a good run); +lines+ what `chi page run
      # NAME --format lines` prints; +json+ the stored page; +stderr+ what
      # the script wrote there.
      Run = Data.define(:ok, :title, :blocks, :error, :lines, :json, :stderr) do
        def ok? = ok
      end

      # A page as chi lists it; +state+ :never_ran, :ok or :failed.
      Listed = Data.define(:name, :bundle, :state)

      module_function

      # @param dir [String] the bundle's folder (its manifest.yml)
      # @param name [String] the page (scripts/NAME.rb, in the manifest's pages:)
      # @param params [Hash] the script's params by name; one it doesn't
      #   declare, or a value it doesn't offer, fails the run
      # @param launch_dir [String, nil] the folder `chi page run` was typed in
      #   (the script's runtime.launch_dir); nil, as from chi web's Refresh
      # @return [Run]
      # @raise [MemoryBundle::Installer::InstallError] what the install refused
      # @raise [Samagotchi::Pages::Missing] no such page
      def run(dir, name, params: {}, launch_dir: nil)
        installed(dir) do
          result = Samagotchi::Pages::Launch.run(name, launch_dir: launch_dir, params: params.to_h { |key, value| [key.to_s, value.to_s] })
          page = result.page
          Run.new(ok: result.ok?, title: page.title, blocks: page.blocks, error: page.error&.message, stderr: result.stderr,
                  lines: PageCommand.lines(page, stderr: (result.stderr unless result.ok?)), json: JSON.generate(page.to_json_hash))
        end
      end

      # The sandbox's pages once the bundle at +dir+ is installed, by name.
      # @return [Array<Listed>]
      def list(dir)
        installed(dir) do
          Samagotchi::Pages::Store.list.map { |page| Listed.new(name: page.name, bundle: page.bundle, state: page.state) }
        end
      end

      # The block, with the bundle as it is in +dir+ now installed: in the
      # current sandbox, else in one of its own.
      def installed(dir, &)
        return Sandbox.with { installed(dir, &) } if Sandbox.current.nil?

        dir = File.expand_path(dir)
        MemoryBundle::Installer.new(source: dir, name: BundleManifest.read(dir: dir).name, scope: "system").run
        yield
      end
      private_class_method :installed
    end
  end
end
