# frozen_string_literal: true

require "spec_helper"
require "digest"
require "tmpdir"
require "samagotchi/memory_bundle/system_bundle"
require "samagotchi/version"

RSpec.describe Samagotchi::MemoryBundle::SystemBundle do
  describe "shipped bundle manifest" do
    let(:dir) { described_class::GEM_BUNDLE_DIR }
    let(:manifest) { Samagotchi::BundleManifest.read(dir: dir) }

    it "lists every bundled memory file" do
      shipped = Dir.glob(File.join(dir, "*.md")).map { |p| File.basename(p) }.sort
      expect(manifest.files.keys.map(&:to_s).sort).to eq(shipped)
    end

    it "is at the gem's version (the two are bumped together)" do
      expect(manifest.version.to_s).to eq(Samagotchi::VERSION)
    end

    it "ships the delegated-session rules, preloaded into every child of a delegate call" do
      expect(manifest.files.keys.map(&:to_s)).to include("delegated.md")
      expect(File.read(File.join(dir, "delegated.md"))).to include("can't delegate further")
    end

    it "teaches skills in identity (every turn's prompt) in at most 6 lines, and in the memory guide" do
      identity = File.read(File.join(dir, "identity.md"))
      paragraph = identity[/^- \*\*Skills\*\*.*?(?=^- \*\*|\z)/m]
      expect(paragraph).to include("skill_<name>", "memory_write", "Changelog", "stop means stop and ask")
      expect(paragraph.lines.size).to be <= 6
      expect(paragraph).to include("when anything looks unexpected", "don't improvise a fix", "including warnings")
      guide = File.read(File.join(dir, "memory_guide.md"))
      expect(guide).to include("## Skills", "# Skill: release", "/skill save")
      expect(guide).to include("When anything looks unexpected", "don't improvise a fix", "including warnings")
    end

    it "keeps context and ask_session in one bullet, with project tools after it" do
      text = File.read(File.join(dir, "self_map.md"))

      expect(text.index("`ask_session`")).to be < text.index("session.max_wakes")
      expect(text.index("- `list_projects`")).to be > text.index("session.max_wakes")
    end

    it "has checksums matching the bundled files (edit a file → refresh its sha256 and bump the version)" do
      manifest.files.each_key do |file_key|
        actual = Digest::SHA256.hexdigest(File.read(File.join(dir, file_key.to_s)))
        expect(manifest.checksum_for(file_key.to_s)).to eq(actual), "stale checksum for #{file_key}"
      end
    end
  end

  describe ".ensure!" do
    around do |example|
      Dir.mktmpdir("system-bundle-spec") do |tmp|
        @tmp = tmp
        old_xdg = ENV["XDG_CONFIG_HOME"]
        ENV["XDG_CONFIG_HOME"] = File.join(tmp, "config")
        example.run
      ensure
        ENV["XDG_CONFIG_HOME"] = old_xdg
      end
    end

    def ship(version, identity)
      # A gem's (or a checkout's) shipped dir: …/lib/samagotchi/bundles/system.
      dir = File.join(@tmp, "gem-#{version}", "lib", "samagotchi", "bundles", "system")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "identity.md"), identity)
      Samagotchi::BundleManifest.write(
        dir: dir, name: described_class::BUNDLE_NAME, version: version, scope: "system",
        files: { "identity.md" => "sha256:#{Digest::SHA256.hexdigest(identity)}" }
      )
      stub_const("#{described_class}::GEM_BUNDLE_DIR", dir)
    end

    def installed_version
      Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).read[:version].to_s
    end

    def installed_identity
      File.read(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))
    end

    it "upgrades when the shipped bundle is newer" do
      ship("0.1.6", "old\n")
      described_class.ensure!
      ship("0.1.10", "new\n")
      described_class.ensure!

      expect(installed_version).to eq("0.1.10")
      expect(installed_identity).to eq("new\n")
    end

    it "records the new version on a conflict, so the next start doesn't warn again" do
      ship("0.1.6", "old\n")
      described_class.ensure!
      File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), "mine\n")
      ship("0.1.10", "new\n")

      expect { described_class.ensure! }.to output(/identity\.md stays behind 0\.1\.10/).to_stderr
      expect { described_class.ensure! }.not_to output.to_stderr
      expect(installed_version).to eq("0.1.10")
      expect(installed_identity).to eq("mine\n")
    end

    it "never takes over an identity.md the user had before the first install" do
      FileUtils.mkdir_p(Samagotchi::MemoryPaths.system_dir)
      File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), "mine\n")
      ship("0.1.6", "old\n")
      described_class.ensure!
      ship("0.1.10", "new\n")
      expect(described_class.sync(dry_run: true).kept).to eq([])
      described_class.ensure!

      expect(installed_identity).to eq("mine\n")
      expect(installed_version).to eq("0.1.10")
      expect(Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).read[:files]).to eq({})
    end

    describe ".sync" do
      it "reports what it did: installed, up to date, updated with kept edits, newer installed" do
        ship("0.1.6", "old\n")
        expect(described_class.sync).to have_attributes(status: :installed, from: nil, to: "0.1.6")
        expect(described_class.sync).to have_attributes(status: :up_to_date, from: "0.1.6", to: "0.1.6")

        File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), "mine\n")
        ship("0.1.10", "new\n")
        result = nil
        expect { result = described_class.sync }.not_to output.to_stderr
        expect(result).to have_attributes(status: :updated, from: "0.1.6", to: "0.1.10", kept: ["identity.md"], warnings: [])

        ship("0.1.8", "older\n")
        expect(described_class.sync).to have_attributes(status: :newer_installed, from: "0.1.10", to: "0.1.8")
      end

      it "merges an edit that doesn't overlap the update, says so in a dry run first, and keeps the old file in the trash" do
        text = ->(intro, tail) { "#{intro}\n\none\ntwo\nthree\nfour\nfive\n\n#{tail}\n" }
        ship("0.1.6", text.call("intro", "tail"))
        described_class.sync
        edited = text.call("my intro", "tail")
        File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), edited)
        ship("0.1.10", text.call("intro", "new tail"))

        expect(described_class.sync(dry_run: true)).to have_attributes(status: :updated, merged: ["identity.md"], kept: [], trash_copy: nil)
        expect(installed_identity).to eq(edited)

        result = described_class.sync
        expect(result).to have_attributes(status: :updated, merged: ["identity.md"], kept: [], warnings: [])
        expect(result.trash_copy).to include("Copied to the trash first: identity.md")
        expect(installed_identity).to eq(text.call("my intro", "new tail"))
        base = Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).base_path("identity.md")
        expect(File.read(base)).to eq(text.call("intro", "new tail"))
      end

      describe "a file marked conflict at the same version" do
        let(:record) { File.join(Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).bundle_dir, "manifest.json") }
        let(:live) { File.join(Samagotchi::MemoryPaths.system_dir, "identity.md") }

        def text(intro: "intro", tail: "tail") = "#{intro}\n\none\ntwo\nthree\nfour\nfive\n\n#{tail}\n"

        # What a user on 0.149 has: the new version, the old base, a mark with no digest.
        def mark_old(mine)
          ship("0.1.6", text)
          described_class.sync
          File.write(live, mine)
          ship("0.1.10", text(tail: "tail\nnew tail"))
          raw = JSON.parse(File.read(record))
          raw["version"] = "0.1.10"
          raw["files"]["identity.md"]["conflict"] = true
          File.write(record, JSON.pretty_generate(raw))
        end

        it "merges once, said in a dry run first, then is up to date, with no echo" do
          mark_old(text(intro: "my intro"))

          expect(described_class.sync(dry_run: true)).to have_attributes(status: :merged, from: "0.1.10", to: "0.1.10", merged: ["identity.md"], trash_copy: nil)
          expect(installed_identity).to eq(text(intro: "my intro"))

          result = described_class.sync
          expect(result).to have_attributes(status: :merged, merged: ["identity.md"], warnings: [])
          expect(result.trash_copy).to include("Copied to the trash first: identity.md")
          expect(result).to be_changed
          expect(installed_identity).to eq(text(intro: "my intro", tail: "tail\nnew tail"))
          expect(installed_version).to eq("0.1.10")

          expect(described_class.sync).to have_attributes(status: :up_to_date, merged: [])
        end

        it "says so at a start that merges, one line in the row's words, and not at the next" do
          mark_old(text(intro: "my intro"))
          expect { described_class.ensure! }.to output(/\A\[samagotchi-system\] merged 0\.1\.10 into your identity\.md; Copied to the trash first: identity\.md \(.*\)\n\z/).to_stderr
          expect { described_class.ensure! }.not_to output.to_stderr
        end

        context "when a start merged it and nothing has said so to anyone" do
          let(:provenance) { Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME) }

          before do
            mark_old(text(intro: "my intro"))
            allow(Samagotchi::Log).to receive(:info) # a worker: the echo reaches no one
            described_class.ensure!
          end

          it "keeps a note on the record, with the version, the time and the old copy's dir" do
            note = provenance.record.merge_notes.first
            expect(note).to have_attributes(file: "identity.md", version: "0.1.10")
            expect(Dir.exist?(note.trash)).to be true
            expect(note.line).to match(/\Amerged 0\.1\.10 into your identity\.md on \d{4}-\d{2}-\d{2} \d{2}:\d{2}\z/)
          end

          it "goes when cleared, and not a later merge's on the same file" do
            notes = described_class.merge_notes
            expect(notes.size).to eq(1)
            described_class.clear_merge_notes(notes)
            expect(described_class.merge_notes).to be_empty
            expect(provenance.read[:files][:"identity.md"].keys).not_to include(:merged_version, :merged_at, :merged_trash)

            provenance.note_merged(["identity.md"], version: "9", trash: nil)
            described_class.clear_merge_notes(notes)
            expect(described_class.merge_notes.map(&:version)).to eq(["9"])

            described_class.clear_merge_notes([], files: ["other.md"])
            expect(described_class.merge_notes.map(&:version)).to eq(["9"])
            described_class.clear_merge_notes([], files: ["identity.md"])
            expect(described_class.merge_notes).to be_empty
          end

          it "doesn't raise when the note can't be written or cleared" do
            allow_any_instance_of(Samagotchi::MemoryBundle::Provenance).to receive(:note_merged).and_raise(Errno::EACCES)
            mark_old(text(intro: "my intro 2"))

            expect { described_class.ensure! }.not_to raise_error
            allow(File).to receive(:read).and_call_original
            allow(File).to receive(:read).with(end_with("manifest.json")).and_raise(Errno::EACCES)
            expect { described_class.clear_merge_notes([]) }.not_to raise_error
          end

          it "stays through a later upgrade" do
            ship("0.1.11", text(intro: "the intro", tail: "tail\nnew tail"))
            described_class.ensure!

            expect(provenance.record.merge_notes.map(&:version)).to eq(["0.1.10"])
          end
        end

        it "keeps what stays behind on a newer install's result" do
          mark_old(text(intro: "my intro"))
          ship("0.1.2", text)

          expect(described_class.sync).to have_attributes(status: :newer_installed, kept: ["identity.md"])
        end

        it "leaves a note whoever merged: one rule for a start and for chi update" do
          mark_old(text(intro: "my intro"))
          expect(described_class.sync.merged).to eq(["identity.md"])
          expect(described_class.merge_notes.map(&:file)).to eq(["identity.md"])
        end

        it "leaves none in a dry run" do
          mark_old(text(intro: "my intro"))
          expect(described_class.sync(dry_run: true).merged).to eq(["identity.md"])
          expect(described_class.merge_notes).to be_empty
        end

        it "leaves a real conflict untouched and silent, start after start" do
          mark_old(text(tail: "my tail"))

          2.times do
            expect { expect(described_class.ensure!).to be(false) }.not_to output.to_stderr
            expect(installed_identity).to eq(text(tail: "my tail"))
            expect(JSON.parse(File.read(record))["files"]["identity.md"]).to include("conflict" => true)
          end
          base = Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).base_path("identity.md")
          expect(File.read(base)).to eq(text)
        end

        it "restores a missing file alone: no merge, no asset touched, the record's version and time kept" do
          mark_old(text(intro: "my intro"))
          dir = described_class::GEM_BUNDLE_DIR
          File.write(File.join(dir, "gone.md"), "gone\n")
          Samagotchi::BundleManifest.write(
            dir: dir, name: described_class::BUNDLE_NAME, version: "0.1.10", scope: "system",
            files: { "identity.md" => { "sha256" => "sha256:#{Digest::SHA256.hexdigest(text(tail: "tail\nnew tail"))}" },
                     "gone.md" => { "sha256" => "sha256:#{Digest::SHA256.hexdigest("gone\n")}", "description" => "What gone is" } }
          )
          provenance = Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME)
          FileUtils.mkdir_p(provenance.guardrails_dir)
          rule = File.join(provenance.guardrails_dir, "r.yml")
          File.write(rule, "x\n")
          inode = File.stat(rule).ino
          was = provenance.read

          expect(described_class.sync(dry_run: true).status).to eq(:restored)
          expect(File.exist?(File.join(Samagotchi::MemoryPaths.system_dir, "gone.md"))).to be false

          expect(described_class.sync).to have_attributes(status: :restored, merged: [], kept: ["identity.md"], warnings: [])
          system_dir = Samagotchi::MemoryPaths.system_dir
          expect(File.read(File.join(system_dir, "gone.md"))).to eq("gone\n")
          expect(File.read(provenance.base_path("gone.md"))).to eq("gone\n")
          expect(provenance.read[:files][:"gone.md"]).to eq(checksum: Digest::SHA256.hexdigest("gone\n"), description: "What gone is")
          expect(File.read(File.join(system_dir, "index.md"))[/^- \*\*gone\*\*.*$/]).to include("from samagotchi-system", "What gone is")
          expect(installed_identity).to eq(text(intro: "my intro"))
          expect(provenance.read[:files][:"identity.md"]).to include(conflict: true)
          expect(provenance.read.slice(:version, :installed_at)).to eq(was.slice(:version, :installed_at))
          expect(File.stat(rule).ino).to eq(inode)

          expect(described_class.sync).to have_attributes(status: :merged, merged: ["identity.md"])
        end

        it "restores a deleted marked file with the bundle's text, and the mark goes" do
          mark_old(text(intro: "my intro"))
          FileUtils.rm_f(live)

          expect(described_class.sync.status).to eq(:restored)
          expect(installed_identity).to eq(text(tail: "tail\nnew tail"))
          expect(JSON.parse(File.read(record))["files"]["identity.md"]).not_to have_key("conflict")
          expect(described_class.sync.status).to eq(:up_to_date)
        end
      end

      it "writes nothing with dry_run" do
        ship("0.1.6", "old\n")
        expect(described_class.sync(dry_run: true).status).to eq(:installed)
        expect(Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).read).to be_nil

        described_class.sync
        ship("0.1.10", "new\n")
        expect(described_class.sync(dry_run: true)).to have_attributes(status: :updated, from: "0.1.6", to: "0.1.10", kept: [])
        File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), "mine\n")
        expect(described_class.sync(dry_run: true).kept).to eq(["identity.md"])
        expect(installed_identity).to eq("mine\n")
        expect(installed_version).to eq("0.1.6")
      end

      # The dry run asks about the manifest's files:, the Installer about
      # MemoryFiles.select. Pinned, not endorsed (Merger::Upgrade#forecast).
      it "keeps nothing in a dry run of a manifest with no files:, where the upgrade itself conflicts" do
        ship("0.1.6", "old\n")
        described_class.sync
        File.write(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"), "mine\n")
        ship("0.1.10", "new\n")
        Samagotchi::BundleManifest.write(dir: described_class::GEM_BUNDLE_DIR, name: described_class::BUNDLE_NAME,
                                         version: "0.1.10", scope: "system", files: {})

        expect(described_class.sync(dry_run: true).kept).to eq([])
        expect(described_class.sync.kept).to eq(["identity.md"])
      end

      it "reports a restored file" do
        ship("0.1.6", "old\n")
        described_class.sync
        File.delete(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))
        expect(described_class.sync.status).to eq(:restored)
        expect(installed_identity).to eq("old\n")
      end

      it "checks a restored file against the manifest's sha, as an installed one" do
        ship("0.1.6", "old\n")
        described_class.sync
        File.delete(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))
        Samagotchi::BundleManifest.write(dir: described_class::GEM_BUNDLE_DIR, name: described_class::BUNDLE_NAME,
                                         version: "0.1.6", scope: "system",
                                         files: { "identity.md" => { "sha256" => "sha256:#{"0" * 64}" } })

        expect(described_class.sync(dry_run: true)).to have_attributes(
          status: :restored,
          warnings: ["Checksum mismatch for identity.md: expected 00000000..., got #{Digest::SHA256.hexdigest("old\n")[0..7]}..."]
        )
        expect(File.exist?(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))).to be(false)

        expect(described_class.sync).to have_attributes(
          status: :restored,
          warnings: ["Checksum mismatch for identity.md: expected 00000000..., got #{Digest::SHA256.hexdigest("old\n")[0..7]}..."]
        )
        expect(installed_identity).to eq("old\n")
      end

      it "shows a checksum mismatch in a dry plan for a fresh install, as the install itself warns" do
        ship("0.1.6", "old\n")
        Samagotchi::BundleManifest.write(dir: described_class::GEM_BUNDLE_DIR, name: described_class::BUNDLE_NAME,
                                         version: "0.1.6", scope: "system",
                                         files: { "identity.md" => { "sha256" => "sha256:#{"0" * 64}" } })
        mismatch = "Checksum mismatch for identity.md: expected 00000000..., got #{Digest::SHA256.hexdigest("old\n")[0..7]}..."

        expect(described_class.sync(dry_run: true)).to have_attributes(status: :installed, to: "0.1.6", warnings: [mismatch])
        expect(Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).read).to be_nil
        expect(File.exist?(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))).to be(false)

        expect(described_class.sync.warnings).to include(mismatch)
      end

      it "shows a checksum mismatch in a dry plan for a system bundle update" do
        ship("0.1.6", "old\n")
        described_class.sync
        ship("0.1.10", "new\n")
        Samagotchi::BundleManifest.write(dir: described_class::GEM_BUNDLE_DIR, name: described_class::BUNDLE_NAME,
                                         version: "0.1.10", scope: "system",
                                         files: { "identity.md" => { "sha256" => "sha256:#{"0" * 64}" } })

        expect(described_class.sync(dry_run: true)).to have_attributes(
          status: :updated,
          warnings: ["Checksum mismatch for identity.md: expected 00000000..., got #{Digest::SHA256.hexdigest("new\n")[0..7]}..."]
        )
        expect(installed_version).to eq("0.1.6")
        expect(installed_identity).to eq("old\n")
      end
    end

    describe "a record an older chi wrote, without the kept manifest" do
      let(:bundle_dir) { File.join(Samagotchi::InstalledBundles.dir, described_class::BUNDLE_NAME) }
      let(:kept) { File.join(bundle_dir, "manifest.yml") }

      def record = JSON.parse(File.read(File.join(bundle_dir, "manifest.json")))

      # What a chi before the kept manifest leaves: no manifest_sha, no installed_by, maybe a file.
      def make_legacy(keep_file: false)
        File.write(File.join(bundle_dir, "manifest.json"), JSON.generate(record.except("manifest_sha", "installed_by")))
        keep_file ? File.write(kept, "name: samagotchi-system\nversion: 0.0.1\n") : FileUtils.rm_f(kept)
      end

      it "keeps the shipped manifest at the same version, once, and nothing else of the record moves" do
        ship("0.1.6", "old\n")
        described_class.sync
        make_legacy
        before = record

        expect(described_class.sync.status).to eq(:up_to_date)
        expect(File.read(kept)).to eq(File.read(File.join(described_class::GEM_BUNDLE_DIR, "manifest.yml")))
        expect(record).to eq(before.merge("manifest_sha" => "sha256:#{Digest::SHA256.file(kept).hexdigest}"))
        expect { described_class.sync }.not_to(change { File.mtime(File.join(bundle_dir, "manifest.json")) })
      end

      it "keeps nothing in a dry run" do
        ship("0.1.6", "old\n")
        described_class.sync
        make_legacy
        described_class.sync(dry_run: true)
        expect(File.exist?(kept)).to be(false)
        expect(record.keys).not_to include("manifest_sha")
      end

      it "keeps it again over a stale file (an older chi rewrote the record)" do
        ship("0.1.6", "old\n")
        described_class.sync
        make_legacy(keep_file: true)
        described_class.sync
        expect(File.read(kept)).to eq(File.read(File.join(described_class::GEM_BUNDLE_DIR, "manifest.yml")))
        expect(Samagotchi::MemoryBundle::Provenance.new(name: described_class::BUNDLE_NAME).record.manifest.origin).to eq(:kept)
      end
    end

    it "leaves a newer installed bundle alone when the shipped one is older" do
      ship("0.1.7", "new\n")
      described_class.ensure!
      ship("0.1.6", "old\n")

      expect(described_class.ensure!).to be(false)
      expect(installed_version).to eq("0.1.7")
      expect(installed_identity).to eq("new\n")
    end

    it "notes a newer installed bundle once per installed/shipped pair" do
      ship("0.1.13", "new\n")
      described_class.ensure!
      ship("0.1.8", "old\n")

      note = "[samagotchi-system] installed system bundle 0.1.13 is newer than this chi's 0.1.8; left as is\n"
      expect { described_class.ensure! }.to output(note).to_stderr
      expect { described_class.ensure! }.not_to output.to_stderr

      ship("0.1.11", "mid\n")
      expect { described_class.ensure! }.to output(/0\.1\.13 is newer than this chi's 0\.1\.11/).to_stderr
      ship("0.1.8", "old\n")
      expect { described_class.ensure! }.not_to output.to_stderr
      expect(installed_identity).to eq("new\n")
    end

    it "notes again after the installed bundle changes" do
      ship("0.1.12", "a\n")
      described_class.ensure!
      ship("0.1.8", "old\n")
      expect { described_class.ensure! }.to output(/0\.1\.12 is newer/).to_stderr

      ship("0.1.13", "b\n")
      described_class.ensure!
      ship("0.1.8", "old\n")
      expect { described_class.ensure! }.to output(/0\.1\.13 is newer/).to_stderr
    end

    it "does not restore a missing file from an older shipped bundle" do
      ship("0.1.7", "new\n")
      described_class.ensure!
      File.delete(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))
      ship("0.1.6", "old\n")

      described_class.ensure!
      expect(installed_version).to eq("0.1.7")
      expect(File).not_to exist(File.join(Samagotchi::MemoryPaths.system_dir, "identity.md"))
    end

    it "installs once, without warnings, when parallel processes start on a fresh config dir" do
      ship("0.1.7", "new\n")
      # The race is timing-dependent: run it on a few fresh config dirs.
      3.times do |round|
        ENV["XDG_CONFIG_HOME"] = File.join(@tmp, "config-#{round}")
        gate_r, gate_w = IO.pipe
        err_r, err_w = IO.pipe
        pids = Array.new(8) do
          fork do
            gate_w.close
            err_r.close
            $stderr.reopen(err_w)
            gate_r.read # released when the parent closes the write end
            described_class.ensure!
            exit!(0)
          end
        end
        gate_r.close
        err_w.close
        gate_w.close
        pids.each { |pid| Process.wait(pid) }

        expect(err_r.read).to eq("")
        expect(installed_version).to eq("0.1.7")
        expect(installed_identity).to eq("new\n")
      end
    end
  end
end
