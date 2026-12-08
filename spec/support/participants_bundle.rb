# frozen_string_literal: true

require "fileutils"
require "samagotchi/audience_roles"
require "samagotchi/bridge/audience_contract"
require "samagotchi/bundle_manifest"
require "samagotchi/hooks"
require "samagotchi/installed_bundles"
require "samagotchi/memory_bundle"
require "samagotchi/memory_bundle/installer"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"
require "samagotchi/session_command_catalog"

# The participants bundle (lib/samagotchi/bundles/participants) for core's
# specs: the participant audience is that bundle's (docs/internals/
# audiences.md), so a spec that builds its registration, or names its fold
# or projector, reads them here, and a spec that invites or sends as a
# participant through chi web installs it (#install!). Not installed is the
# suite's default, as on a new machine.
module ParticipantsBundle
  NAME = "participants"
  DIR = File.join(Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR, NAME)

  module_function

  # The bundle's declaration (chi.audience), its plugin loaded from the
  # source once per process as the worker loads the installed copy.
  # @return [Samagotchi::Bridge::AudienceContract::Declaration]
  def declaration
    @declaration ||= begin
      declared = Samagotchi::Bridge::AudienceContract::Declared.new
      manifest = Samagotchi::BundleManifest.read(dir: DIR)
      parts = manifest.plugin_parts.keys.map { |part| File.join(DIR, part) }
      Samagotchi::Plugin::Loader.register_file(NAME, File.join(DIR, manifest.plugin[:file]),
                                               registries(declared), parts: parts)
      declared.fetch("participant")
    end
  end

  # What its plugin registers into: +declared+ audiences, core's built-in
  # commands (its /share and /participants take the fallbacks' places), and
  # a hooks registry of its own (its chip's two hooks).
  def registries(declared)
    Samagotchi::Plugin::Registries.new(audiences: declared, hooks: Samagotchi::Hooks::Registry.new,
                                       commands: Samagotchi::SessionCommandCatalog.register_builtins(Samagotchi::Commands::Registry.new))
  end

  # Its registration with core's who-fields, as Worker#audiences builds it.
  # @return [Samagotchi::Bridge::Audiences::Registration]
  def registration(watch:, cwd:, secrets:, session_dir:, first_turn_id: -> {})
    Samagotchi::AudienceRoles.registration(
      declaration, Samagotchi::AudienceRoles::Env.new(watch: watch, cwd: cwd, secrets: secrets, session_dir: session_dir,
                                                      first_turn_id: first_turn_id)
    )
  end

  # The bundle's fold and projector classes (each load's own constants).
  def fold_class = declaration.fold.call.class
  def projector_class = declaration.projector.call(nil).class

  # Installs the shipped bundle into this process's bundles dir (the
  # suite's config home: an example that installs it uninstalls it,
  # #uninstall!), as `chi bundle install participants` does.
  def install!
    Samagotchi::MemoryBundle::Installer.new(source: DIR, name: NAME, scope: "system", strict: true).run
  end

  def uninstall!(dir: Samagotchi::InstalledBundles.dir)
    FileUtils.rm_rf(File.join(dir, NAME))
  end
end

# `participants_installed: true` on an example group: the bundle is
# installed around each example (#install!), so chi share and chi web's
# participant routes run as with it.
RSpec.configure do |config|
  config.around(:each, :participants_installed) do |example|
    ParticipantsBundle.install!
    example.run
  ensure
    ParticipantsBundle.uninstall!
  end
end
