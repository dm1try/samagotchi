# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "yaml"
require "samagotchi/memory_bundle/source_files"
require "samagotchi/memory_bundle/installer"
require "samagotchi/plugin/loader"

# The one way a bundle folder's plugin files are read and checked: the
# install and a plugin trial (hot reload B) share it.
RSpec.describe Samagotchi::MemoryBundle::SourceFiles do
  let(:dir) { Dir.mktmpdir("source-files-") }
  let(:outside) { Dir.mktmpdir("source-files-outside-") }

  after { FileUtils.rm_rf([dir, outside]) }

  def manifest(parts: {}, plugin: true)
    data = { "name" => "spikey", "version" => "1.0.0", "files" => {} }
    if plugin
      data["plugin"] = { "file" => "plugin.rb", "sha256" => "sha256:#{"0" * 64}" }
      data["plugin"]["parts"] = parts.to_h { |part| [part, "sha256:#{"0" * 64}"] } unless parts.empty?
    end
    path = File.join(outside, "manifest.yml")
    File.write(path, YAML.dump(data))
    Samagotchi::BundleManifest.new(path: path)
  end

  def write(name, text = "# #{name}\n") = File.write(File.join(dir, name), text)

  it "lists the parts in their manifest order, then the plugin file, as Source.read takes them" do
    %w[plugin.rb b.rb a.rb].each { |name| write(name) }
    entries = described_class.plugin_entries(dir, manifest(parts: %w[b.rb a.rb]))
    expect(entries).to eq([["b.rb", File.join(dir, "b.rb")], ["a.rb", File.join(dir, "a.rb")], ["plugin.rb", File.join(dir, "plugin.rb")]])
    expect(Samagotchi::Plugin::Source.read(entries).files.map(&:text)).to eq(["# b.rb\n", "# a.rb\n", "# plugin.rb\n"])
  end

  it "has no entries without a plugin" do
    expect(described_class.plugin_entries(dir, manifest(plugin: false))).to eq([])
  end

  it "refuses a missing plugin file before a missing part, in the install's words" do
    expect { described_class.plugin_entries(dir, manifest(parts: %w[a.rb])) }
      .to raise_error(described_class::Refused, "the manifest names plugin plugin.rb, which the bundle doesn't have")
    write("plugin.rb")
    expect { described_class.plugin_entries(dir, manifest(parts: %w[a.rb])) }
      .to raise_error(described_class::Refused, Samagotchi::BundleManifest.missing_part("a.rb"))
  end

  it "refuses a plugin file or a part that is a link" do
    File.write(File.join(outside, "real.rb"), "# real\n")
    File.symlink(File.join(outside, "real.rb"), File.join(dir, "plugin.rb"))
    expect { described_class.plugin_entries(dir, manifest) }
      .to raise_error(described_class::Refused, "plugin plugin.rb is a symlink") { |error| expect(error.linked).to be true }

    FileUtils.rm_f(File.join(dir, "plugin.rb"))
    write("plugin.rb")
    File.symlink(File.join(outside, "real.rb"), File.join(dir, "a.rb"))
    expect { described_class.plugin_entries(dir, manifest(parts: %w[a.rb])) }
      .to raise_error(described_class::Refused, "plugin part a.rb is a symlink") { |error| expect(error.linked).to be true }
  end

  it "counts a file whose folder resolves outside the bundle as linked" do
    FileUtils.mkdir_p(File.join(outside, "lib"))
    File.write(File.join(outside, "lib", "x.rb"), "")
    File.symlink(File.join(outside, "lib"), File.join(dir, "lib"))
    expect(described_class.linked?(File.join(dir, "lib", "x.rb"), dir)).to be true
    write("plugin.rb")
    expect(described_class.linked?(File.join(dir, "plugin.rb"), dir)).to be false
  end

  it "is what the install refuses with" do
    src = File.join(dir, "bundle")
    FileUtils.mkdir_p(src)
    File.write(File.join(outside, "real.rb"), "class Plugin; def register(chi); end; end\n")
    File.symlink(File.join(outside, "real.rb"), File.join(src, "plugin.rb"))
    File.write(File.join(src, "manifest.yml"), <<~YAML)
      name: linky
      version: 1.0.0
      files: {}
      plugin:
        file: plugin.rb
    YAML
    with_config_home(File.join(dir, "config")) do
      installer = Samagotchi::MemoryBundle::Installer.new(source: src, name: "linky", scope: "system", strict: true)
      expect { installer.run }.to raise_error(Samagotchi::MemoryBundle::Installer::InstallError, /plugin plugin.rb is a symlink/)
    end
  end
end
