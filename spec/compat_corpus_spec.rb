# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require_relative "support/compat_corpus"

RSpec.describe CompatCorpus do
  def with_version_dirs(*names)
    Dir.mktmpdir("chi-compat-corpus-helper-") do |dir|
      names.each { |name| FileUtils.mkdir_p(File.join(dir, name)) }
      yield dir
    end
  end

  it "returns the release and previous corpora in newest-first order" do
    with_version_dirs("0.191.0", "0.192.0", "not-a-version") do |dir|
      expect(described_class.versions_to_check(dir, "0.192.0")).to eq(["0.192.0", "0.191.0"])
    end

    with_version_dirs("0.192.0", "0.193.0") do |dir|
      expect(described_class.versions_to_check(dir, "0.193.0")).to eq(["0.193.0", "0.192.0"])
    end
  end

  it "returns only the newest corpus at or below an old lone version" do
    with_version_dirs("0.160.0") do |dir|
      expect(described_class.versions_to_check(dir, "0.192.0")).to eq(["0.160.0"])
    end
  end
end
