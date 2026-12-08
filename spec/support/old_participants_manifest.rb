# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "yaml"
require "samagotchi/memory_bundle/installer"
require "samagotchi/memory_bundle/provenance"

# The participants bundle as 0.205.0 installed it (participants 0.2.0): its
# kept manifest.yml has the participants block chi no longer reads
# (Panels.block refuses it). Installed as this chi installs a bundle, then
# its kept manifest swapped for 0.2.0's, the record's manifest_sha its
# sha: what a chi update to this release finds until `chi update` upgrades
# the bundle. Needs a config home (with_config_home).
module OldParticipantsManifest
  PANELS = [
    { "name" => "rules", "slot" => "participant_bar", "visible_to" => "participants.view",
      "blocks" => [{ "text" => "chi acts under the owner's rules" }] },
    { "name" => "share", "slot" => "session_bar", "label" => "participants", "title" => "Participants",
      "blocks" => ["participants"] }
  ].freeze

  # @param root [String] a scratch folder for the bundle's source
  def install_old_participants!(root)
    source = File.join(root, "src-participants-0.2.0")
    FileUtils.mkdir_p(source)
    manifest = { "name" => "participants", "version" => "0.2.0", "scope" => "system", "files" => {} }
    File.write(File.join(source, "manifest.yml"), YAML.dump(manifest))
    # Not chi's copy of participants (a shipped name): forced, as --force would.
    Samagotchi::MemoryBundle::Installer.new(source: source, name: "participants", scope: "system", strict: true, force: true).run

    record = Samagotchi::MemoryBundle::Provenance.new(name: "participants").record
    File.write(record.kept_manifest_path, YAML.dump(manifest.merge("panels" => PANELS)))
    json = File.join(record.dir, "manifest.json")
    raw = JSON.parse(File.read(json))
    raw["manifest_sha"] = "sha256:#{Digest::SHA256.file(record.kept_manifest_path).hexdigest}"
    File.write(json, JSON.generate(raw))
  end
end
