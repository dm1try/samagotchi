# frozen_string_literal: true

require "spec_helper"
require "open3"

# The participants epic's ratchet (P5 plan Q4): the core Ruby files that
# name participants, listed in spec/fixtures/participants_core_files.txt.
# The list only shrinks: a core file that starts naming them fails here
# (put what it does in the participants bundle, lib/samagotchi/bundles/
# participants, or add the file to the list in the same commit, saying why
# in the commit). A file that stops naming them passes; take it off the
# list then.
RSpec.describe "core files naming participants" do
  root = File.expand_path("..", __dir__)
  list = File.join(root, "spec", "fixtures", "participants_core_files.txt")

  it "adds none to the list" do
    out, status = Open3.capture2("git", "-C", root, "grep", "-l", "-i", "participant", "--",
                                 "lib/**/*.rb", ":!lib/samagotchi/bundles/participants/**")
    skip "not a git checkout" unless status.success? || status.exitstatus == 1

    named = out.lines.map(&:chomp)
    expect(named - File.readlines(list, chomp: true)).to eq([])
  end
end
