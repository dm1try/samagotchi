# frozen_string_literal: true

require "json"
require "tmpdir"
require "spec_helper"
require "samagotchi/pages"
require "samagotchi/pages/launch"
require "samagotchi/this_chi"
require "samagotchi/memory_bundle/source"
require_relative "support/bundle_pages"

# Pages a bundle ships (a manifest's pages:, Pages::Bundled): listed and run
# as the owner's own, shadowed by the owner's NAME.rb, never removed.
RSpec.describe Samagotchi::Pages::Bundled do
  include BundlePages

  let(:tmp) { Dir.mktmpdir("pages-bundled") }
  let(:pages) { Samagotchi::Pages }
  let(:store) { Samagotchi::Pages::Store }

  around do |example|
    with_env("XDG_CONFIG_HOME" => File.join(tmp, "config"), "XDG_STATE_HOME" => File.join(tmp, "state")) { example.run }
  ensure
    FileUtils.rm_rf(tmp)
  end

  def own(name, body) = FileUtils.mkdir_p(pages.scripts_dir) && File.write(pages.user_script_path(name), body)

  it "lists a bundle's page with no pages folder, and runs it there" do
    scripts = install_page_bundle
    expect(described_class.all.map(&:to_h)).to eq([{ name: "board", bundle: "pager", file: "board.rb",
                                                     path: File.join(scripts, "board.rb") }])
    expect(File.exist?(pages.scripts_dir)).to be(false)
    listed = store.list
    expect(listed.map { |page| [page.name, page.bundle, page.script, page.state] })
      .to eq([["board", "pager", File.join(scripts, "board.rb"), :never_ran]])

    result = Samagotchi::Pages::Launch.run("board")
    expect(result).to be_ok, result.stderr
    expect(result.page.blocks).to eq([{ "type" => "text", "text" => "bundled" }])
    expect(result.page.bundle).to eq("pager")
  end

  it "runs the owner's own NAME.rb instead: it shadows the bundle's page" do
    install_page_bundle
    own("board", "page 'Mine' do |ui|\n  ui.text 'mine'\nend\n")
    expect(pages.script_path("board")).to eq(pages.user_script_path("board"))
    expect(pages.bundled("board")).to be_nil
    expect(store.list.map { |page| [page.name, page.bundle] }).to eq([["board", nil]])
    expect(Samagotchi::Pages::Launch.run("board").page.blocks.first["text"]).to eq("mine")
  end

  it "refuses to remove a bundle's page and leaves its script; removing the owner's own brings the bundle's back" do
    scripts = install_page_bundle
    Samagotchi::Pages::Launch.run("board")
    expect { store.remove("board") }.to raise_error(Samagotchi::Pages::FromBundle,
                                                    "page board comes with the pager bundle: uninstall the bundle or write your " \
                                                    "own #{Samagotchi::Paths.tilde(pages.user_script_path("board"))}")
    expect(File.file?(File.join(scripts, "board.rb"))).to be(true)
    expect(store.read("board").state).to eq(:ok)

    own("board", "page('Mine') { }\n")
    store.remove("board")
    expect(File.exist?(pages.user_script_path("board"))).to be(false)
    expect(File.file?(File.join(scripts, "board.rb"))).to be(true)
    expect(store.read("board")).to have_attributes(state: :never_ran, bundle: "pager")
  end

  it "runs nothing when the bundle's script isn't as installed: the run fails with the refusal" do
    scripts = install_page_bundle
    File.write(File.join(scripts, "board.rb"), "page('Edited') { |ui| ui.text 'edited' }\n")
    result = Samagotchi::Pages::Launch.run("board")
    expect(result).not_to be_ok
    expect(result.page.error.message).to eq("bundle pager's scripts/board.rb differs from the installed one (reinstall the bundle)")
    expect(result.page.blocks).to eq([])
  end

  it "runs nothing when a script the page may load isn't as installed: the run fails with that file's refusal" do
    page = "require_relative 'numbers'\npage('X') { |ui| ui.text Numbers::ONE.to_s }\n"
    scripts = install_page_bundle(pages: { "board.rb" => page }, helpers: { "numbers.rb" => "module Numbers; ONE = 1; end\n", "notes.sh" => "true\n" })
    File.write(File.join(scripts, "notes.sh"), "false\n") # no Ruby: no page loads it
    expect(Samagotchi::Pages::Launch.run("board").page.blocks).to eq([{ "type" => "text", "text" => "1" }])

    File.write(File.join(scripts, "numbers.rb"), "module Numbers; ONE = 2; end\n")
    result = Samagotchi::Pages::Launch.run("board")
    expect(result).not_to be_ok
    expect(result.page.error.message).to eq("bundle pager's scripts/numbers.rb differs from the installed one (reinstall the bundle)")
    expect(result.page.blocks).to eq([{ "type" => "text", "text" => "1" }]) # the last good result
  end

  it "runs nothing when the bundle's script is gone: the run fails with the same refusal, not \"no page\"" do
    scripts = install_page_bundle
    FileUtils.rm_f(File.join(scripts, "board.rb"))
    expect(store.list.map(&:name)).to eq(["board"])
    expect(pages.exists?("board")).to be(true)
    result = Samagotchi::Pages::Launch.run("board")
    expect(result).not_to be_ok
    expect(result.page.error.message).to eq("bundle pager's scripts/board.rb is missing (reinstall the bundle)")
    expect(pages.exists?("nope")).to be(false)
  end

  it "ships no page when the bundle's kept manifest.yml was edited, and says so in the log once" do
    install_page_bundle
    described_class.reset_warnings!
    kept = File.join(Samagotchi::InstalledBundles::Dir.new(name: "pager").scripts_dir, "..", "manifest.yml")
    File.write(kept, "#{File.read(kept)}# edited\n")
    allow(Samagotchi::Log).to receive(:warn).and_call_original
    expect(store.list).to eq([])
    expect(described_class.all).to eq([])
    expect(Samagotchi::Log).to have_received(:warn).with(:web, "bundle_pages_unread", hash_including(bundle: "pager", why: "edited")).once
  end

  it "lists none from a bundle this chi is too old for" do
    install_page_bundle(requires_chi: ">= 999.0.0", force: true)
    expect(described_class.all).to eq([])
    expect(store.list).to eq([])
  end

  describe "what \"no page NAME\" adds (.why_missing)" do
    let(:bundle_dir) { File.join(Samagotchi::InstalledBundles.dir, "pager") }

    def message(name) = pages::Missing.new(name).message

    it "names the chi a too new bundle needs, and how to update this one" do
      install_page_bundle(requires_chi: ">= 999.0.0", force: true)
      allow(Samagotchi::ThisChi).to receive(:update_step).and_return("chi update")
      expect(message("board")).to eq("no page board: bundle pager has it, but it requires chi >= 999.0.0 " \
                                     "(this is chi #{Samagotchi::VERSION}): chi update")
    end

    it "names the install of a shipped bundle that isn't installed" do
      expect(message("schedules")).to eq("no page schedules: bundle schedules isn't installed: chi bundle install schedules")
    end

    {
      "edited" => ->(dir) { File.write(File.join(dir, "manifest.yml"), "# edited\n", mode: "a") },
      "of another install (its sha isn't recorded)" => lambda do |dir|
        path = File.join(dir, "manifest.json")
        File.write(path, JSON.generate(JSON.parse(File.read(path)).except("manifest_sha")))
      end,
      "beside a manifest.json that doesn't read" => ->(dir) { File.write(File.join(dir, "manifest.json"), "{oops") }
    }.each do |state, break_it|
      it "points to chi bundle status when the kept manifest.yml is #{state}" do
        install_page_bundle
        break_it.call(bundle_dir)
        expect(message("board")).to eq("no page board: bundle pager has it, but chi can't use its installed manifest: chi bundle status pager")
      end
    end

    context "when chi ships the bundle with the page" do
      before do
        shipped = File.join(tmp, "shipped")
        FileUtils.mkdir_p(File.join(shipped, "pager"))
        File.write(File.join(shipped, "pager", "manifest.yml"), "name: pager\npages: [board.rb]\n")
        stub_const("Samagotchi::MemoryBundle::SourceNormalizer::SHIPPED_DIR", shipped)
      end

      it "points to chi bundle status when the kept manifest.yml is gone" do
        install_page_bundle
        FileUtils.rm_f(File.join(bundle_dir, "manifest.yml"))
        expect(message("board")).to eq("no page board: bundle pager has it, but chi can't use its installed manifest: chi bundle status pager")
      end

      it "points to chi bundle upgrade when the installed version has no such page" do
        install_page_bundle(pages: { "other.rb" => BundlePages::PAGE_BODY })
        expect(message("board")).to eq("no page board: bundle pager has it, but not in the installed version: chi bundle upgrade pager")
      end

      it "names the source of a dev install that doesn't list the page: an upgrade refuses it" do
        src = File.join(tmp, "src")
        FileUtils.mkdir_p(src)
        File.write(File.join(src, "manifest.yml"), "name: pager\nversion: 1.0.0\nfiles: {}\n")
        Samagotchi::MemoryBundle::Installer.new(source: src, name: "pager", scope: "system", dev: true).run
        expect(message("board")).to eq("no page board: bundle pager has it, but this is a dev install, " \
                                       "whose source doesn't list it: add board.rb to pages: in #{src}/manifest.yml")
      end
    end

    it "adds nothing for a name no bundle has, nor for a page that is there now" do
      install_page_bundle
      expect(message("typo")).to eq("no page typo")
      expect(message("board")).to eq("no page board")
    end

    it "adds nothing when looking fails, and logs it" do
      Samagotchi::Degrade.reset!
      allow(Samagotchi::Log).to receive(:warn)
      allow(Samagotchi::InstalledBundles).to receive(:each).and_raise(Errno::EACCES)
      expect(message("schedules")).to eq("no page schedules")
      expect(Samagotchi::Log).to have_received(:warn).with(:web, "page_reason_unknown", hash_including(page: "schedules"))
    end
  end
end
