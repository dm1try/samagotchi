# frozen_string_literal: true

require "spec_helper"
require "samagotchi/memory_bundle/pin/files"
require "tmpdir"

RSpec.describe Samagotchi::MemoryBundle::Pin::Files do
  let(:error) { Samagotchi::MemoryBundle::Pin::Error }
  let(:tmp) { Dir.mktmpdir("pin-files") }
  let(:manifest) { "name: nah\nversion: 0.2.1\nfiles:\n  security.md: sha256:00\n" }
  let(:bundle_files) do
    ["LICENSE", "extra.txt", "manifest.yml", "notes/README.md", "plugin.rb", "scripts/Rakefile", "scripts/run", "security.md", "spec/nah_spec.rb"]
  end
  let(:repo_files) do
    [".github/workflows/test.yml", ".gitignore", "AGENTS.md", "CHANGELOG.md", "CLAUDE.md", "CODE_OF_CONDUCT.md", "CONTRIBUTING", "Gemfile",
     "Gemfile.lock", "README.markdown", "Rakefile", "nah.gemspec", "spec/.rspec"]
  end

  before { (bundle_files + repo_files).each { |path| write(path, path == "manifest.yml" ? manifest : "#{path}\n") } }
  after { FileUtils.remove_entry(tmp) }

  def write(path, text, dir: tmp)
    file = File.join(dir, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, text)
    File.chmod(path == "scripts/run" ? 0o755 : 0o644, file)
  end

  def digest = described_class.digest(tmp)

  it "leaves out dot paths and a repo's own top-level files, but nothing the manifest lists" do
    expect(described_class.split(tmp)).to eq([bundle_files, repo_files])
  end

  # The digest is in every pin: a change of how it is made breaks them all.
  it "makes this digest of these files, today and in every later chi" do
    expect(digest).to eq("sha256:17a191056362b92eb37cb645a9b0d0d0f0578839e346f219e3c2cd934704aa27")
  end

  it "makes the same digest in another folder, from the bundle's files alone" do
    Dir.mktmpdir do |other|
      bundle_files.reverse_each { |path| write(path, File.read(File.join(tmp, path)), dir: other) }
      expect(described_class.digest(other)).to eq(digest)
    end
  end

  it "keeps the digest when only a repo file, or a group's or a reader's mode, changes" do
    before = digest
    write("README.markdown", "new\n")
    File.chmod(0o600, File.join(tmp, "plugin.rb"))
    File.chmod(0o700, File.join(tmp, "scripts/run"))
    expect(digest).to eq(before)
  end

  it "changes the digest with a byte, a name, the x bit or a new spec file" do
    changes = [-> { write("plugin.rb", "plugin.rB\n") },
               -> { File.rename(File.join(tmp, "extra.txt"), File.join(tmp, "extrb.txt")) },
               -> { File.chmod(0o755, File.join(tmp, "plugin.rb")) },
               -> { write("spec/more_spec.rb", "") }]
    digests = [digest, *changes.map { |change| change.call.then { digest } }]
    expect(digests.uniq.size).to eq(5)
  end

  it "refuses tests in test/, with or without a spec/" do
    write("test/nah_test.rb", "")
    expect { digest }.to raise_error(error, %r{\Atest/nah_test.rb: a pinned bundle keeps its tests in spec/})
    FileUtils.rm_r(File.join(tmp, "spec"))
    expect { digest }.to raise_error(error, %r{\Atest/nah_test.rb: a pinned bundle keeps its tests in spec/})
  end

  it "refuses test/ when all in it has a dot name" do
    write("test/.hidden", "")
    expect { digest }.to raise_error(error, %r{\Atest/.hidden: a pinned bundle keeps its tests in spec/})
  end

  it "refuses a file the manifest lists that the folder doesn't have, also by another case or a longer way" do
    %w[gone.md Security.md ./security.md ../security.md].each do |name|
      write("manifest.yml", "#{manifest}  #{name}: sha256:00\n")
      expect { digest }.to raise_error(error, %r{/manifest.yml names #{Regexp.escape(name)}, which isn't there\z})
    end
  end

  it "refuses a link, also to a folder, a missing file, or under a name that is left out" do
    { "scripts/link" => "run", "more" => "notes", "gone.md" => "nowhere", ".link" => "extra.txt" }.each do |link, target|
      File.symlink(target, File.join(tmp, link))
      expect { digest }.to raise_error(error, /\A#{Regexp.escape(link)} is a symlink/)
      File.delete(File.join(tmp, link))
    end
  end

  it "refuses a file of another kind" do
    File.mkfifo(File.join(tmp, "pipe"))
    expect { digest }.to raise_error(error, /\Apipe is not a regular file/)
  end

  it "refuses a path that isn't ASCII" do
    write("notes/über.md", "")
    expect { digest }.to raise_error(error, /paths are plain ASCII/)
  end

  it "refuses a folder with no manifest, or one that doesn't read" do
    write("manifest.yml", "name: nah\n")
    expect { digest }.to raise_error(error, "manifest missing required field: version")
    File.delete(File.join(tmp, "manifest.yml"))
    expect { digest }.to raise_error(error, /\Amanifest.yml not found/)
  end
end
