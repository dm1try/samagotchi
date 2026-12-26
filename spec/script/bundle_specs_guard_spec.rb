# frozen_string_literal: true

require "open3"
require "rbconfig"

# rake bundles:specs requires this guard in every bundle-spec child. A fake
# loaded feature keeps the check itself quick and independent of the suite.
RSpec.describe "bundle specs guard" do
  let(:root) { File.expand_path("../..", __dir__) }

  def run(loaded: false)
    code = loaded ? '$LOADED_FEATURES << "/repo/spec/spec_helper.rb"' : ""
    Open3.capture3(RbConfig.ruby, "-r./script/bundle_specs_guard", "-e", code, chdir: root)
  end

  it "passes when spec_helper was not loaded" do
    _out, err, status = run

    expect(status.exitstatus).to eq(0)
    expect(err).to be_empty
  end

  it "fails when spec_helper was loaded" do
    _out, err, status = run(loaded: true)

    expect(status.exitstatus).to eq(1)
    expect(err).to include("must run without spec/spec_helper.rb")
  end
end
