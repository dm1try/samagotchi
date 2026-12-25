# frozen_string_literal: true

require "spec_helper"
require "samagotchi/memory_bundle/pin"
require "tmpdir"

RSpec.describe Samagotchi::MemoryBundle::Pin do
  let(:fields) do
    { "name" => "nah", "repo" => "https://example.invalid/nah", "tag" => "v0.2.1", "commit" => "a1" * 20, "digest" => "sha256:#{"b2" * 32}" }
  end

  it "reads its fields and gives them back" do
    pin = described_class.read(fields)
    expect(pin.tag).to eq("v0.2.1")
    expect(pin.to_h).to eq(fields)
  end

  it "names a field that is missing or empty" do
    fields.each_key do |field|
      [fields.except(field), fields.merge(field => nil), fields.merge(field => "")].each do |hash|
        expect { described_class.read(hash) }.to raise_error(described_class::Error, /\Athe pin has no #{field}: it is /)
      end
    end
  end

  it "names a field that is malformed" do
    bad = {
      "name" => ["../nah", "nah/x", "-nah", "nah\n", 1],
      "repo" => ["git@example.invalid:x/nah", "http://example.invalid/nah", "ssh://example.invalid/nah", "/a/folder",
                 "https://example.invalid/nah#v1", "https://example.invalid/a b", "https://", "--upload-pack=x",
                 "https://example.invalid/\0nah", "https://example.invalid/\e[1m", "https://example.invalid/\xFF"],
      "tag" => ["0.2.1", "v0.2", "v0.2.1-rc1", "main", "v0.2.1\n"],
      "commit" => ["a1b2c3d", "A1" * 20, "a1" * 21],
      "digest" => ["b2" * 32, "sha256:b2", "sha256:#{"B2" * 32}"]
    }
    bad.each do |field, values|
      values.each do |value|
        expect { described_class.read(fields.merge(field => value)) }
          .to raise_error(described_class::Error, /\Athe pin's #{field} #{Regexp.escape(value.inspect)} is not /)
      end
    end
  end

  describe ".check_requires_chi" do
    def check(more)
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "manifest.yml"), "name: nah\nversion: 0.2.1\n#{more}")
        described_class.check_requires_chi(dir, "0.225.0")
      end
    end

    it "takes a bundle that asks for that chi, an older one, or none" do
      ["", "requires_chi: \">= 0.225.0\"\n", "requires_chi: \">= 0.41.0\"\n"].each { |more| expect { check(more) }.not_to raise_error }
    end

    it "refuses one that asks for a newer chi, in the install's words" do
      expect { check("requires_chi: \">= 0.226.0\"\n") }
        .to raise_error(described_class::Error, "nah 0.2.1: it requires chi >= 0.226.0 (this is chi 0.225.0)")
    end

    it "refuses the marker for the next chi, whatever its value" do
      ["true", "false", "", "the new hook"].each do |value|
        expect { check("requires_chi_next: #{value}\n") }.to raise_error(described_class::Error, /\Anah: requires_chi_next is only for bundles inside/)
      end
    end

    it "refuses a manifest that doesn't read" do
      expect { check("plugin: x\n") }.to raise_error(described_class::Error, /plugin: must be a mapping/)
    end
  end
end
