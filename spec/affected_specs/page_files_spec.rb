# frozen_string_literal: true

require_relative "../../script/affected_specs/picker"

# script/affected-specs runs the page tests for a change to one of
# PAGE_FILES: a file of the repo a page test reads or imports must be there.
RSpec.describe "AffectedSpecs::PAGE_FILES" do
  root = File.expand_path("../..", __dir__)

  # The files of the repo +text+ (of a file in +dir+) names from its own
  # folder ("../../shared/x.json"); a folder stands for a file in it.
  def self.named_in(text, dir, root)
    text.scan(%r{["'`]((?:\.\./)+[^"'`$\s]+)["'`]}).flatten.filter_map do |name|
      full = File.expand_path(name, dir)
      next unless full.start_with?("#{root}/") && File.exist?(full)

      path = full.delete_prefix("#{root}/")
      File.directory?(full) ? "#{path}/probe.json" : path
    end
  end

  reads = Dir.glob("spec/web/public/**/*.js", base: root).sort.to_h do |test|
    full = File.join(root, test)
    [test, named_in(File.read(full), File.dirname(full), root)]
  end

  it "finds what the page tests read outside the page" do
    expect(reads.values.flatten).to include("spec/shared/turn_drawings/probe.json", "spec/fixtures/composer_routes.json",
                                            "lib/samagotchi/steer.rb", "eslint.config.js", "spec/e2e/support/env.js")
  end

  it "has every file a page test names" do
    missing = reads.flat_map do |test, paths|
      paths.uniq.reject { |path| AffectedSpecs::Picker.page_file?(path) }.map { |path| "#{test} reads #{path}: add it to PAGE_FILES" }
    end

    expect(missing).to eq([])
  end
end
