# frozen_string_literal: true

require "spec_helper"
require "samagotchi/reload_command"

RSpec.describe Samagotchi::ReloadCommand::Line do
  def parse(args) = described_class.parse(args).to_h.compact.except(:yes).merge(yes: described_class.parse(args).yes)

  it "reads each form, a path to the line's end as typed" do
    expect(parse("")).to eq(form: :list_all, yes: false)
    expect(parse(" spikey")).to eq(form: :installed, name: "spikey", yes: false)
    expect(parse("spikey --from /tmp/a  b/-y")).to eq(form: :from, name: "spikey", path: "/tmp/a  b/-y", yes: false)
    expect(parse("spikey --back")).to eq(form: :back, name: "spikey", yes: false)
    expect(parse("spikey --to ABC12 --yes")).to eq(form: :to, name: "spikey", prefix: "abc12", yes: true)
    expect(parse("spikey --to abc -y")).to eq(form: :to, name: "spikey", prefix: "abc", yes: true)
    expect(parse("spikey --save ~/x y")).to eq(form: :save, name: "spikey", path: "~/x y", yes: false)
    expect(parse("spikey --to ab --save d")).to eq(form: :save, name: "spikey", path: "d", prefix: "ab", yes: false)
    expect(parse("spikey --list")).to eq(form: :list, name: "spikey", yes: false)
    expect(parse("spikey --out")).to eq(form: :out, name: "spikey", yes: false)
    expect(parse("spikey --out --yes")).to eq(form: :out, name: "spikey", yes: true)
    expect(parse("--yes spikey --OUT")).to eq(form: :out, name: "spikey", yes: true)
  end

  it "refuses --out beside any other flag, and --yes away from --to and --out, in their words" do
    ["spikey --out --back", "spikey --out --list", "spikey --out --to ab", "spikey --out --out", "spikey --out --from /x",
     "spikey --out --save d"].each do |line|
      expect(described_class.parse(line).error).to eq(:usage), line
    end
    expect(described_class.parse("spikey --back --yes").error).to eq(:yes)
    expect(described_class::ERRORS[:yes]).to eq("--yes goes only with --to HASH or --out (the line a question names)")
    expect(described_class::ERRORS[:usage]).to eq("usage: /reload [NAME [--from PATH | --back | --to HASH [--yes] | " \
                                                  "[--to HASH] --save DIR | --list | --out [--yes]]]")
  end

  it "reads A2's --yes [HASH] as plain /reload NAME, a hash only beside a name" do
    expect(parse("spikey --yes")).to eq(form: :installed, name: "spikey", yes: false)
    expect(parse("spikey --yes cafebabe1")).to eq(form: :installed, name: "spikey", yes: false)
    expect(parse("--yes cafebabe")).to eq(form: :installed, name: "cafebabe", yes: false)
  end

  it "refuses what is none of the forms, each with its error" do
    expect(described_class.parse("a b").error).to eq(:usage)
    expect(described_class.parse("../x").error).to eq(:usage)
    expect(described_class.parse("spikey --to xyz").error).to eq(:hash)
    expect(described_class.parse("spikey --to").error).to eq(:hash)
    expect(described_class.parse("spikey --back -y").error).to eq(:yes)
    expect(described_class.parse("spikey -y --from /x").error).to eq(:yes)
    expect(described_class.parse("spikey --from").error).to eq(:no_path)
    expect(described_class.parse("spikey --from /a\nb").error).to eq(:control)
    ["/a\u00A0--yes", "/a\u2028b", "/a\u2029b", "/a\u202Eb", "/a\u200Bb", "/a\u3000b"].each do |path|
      expect(described_class.parse("spikey --from #{path}").error).to eq(:unseen), path.inspect
      expect(described_class.parse("spikey --save #{path}").error).to eq(:unseen), path.inspect
    end
    expect(described_class.parse("spikey --from /a  b/ü").path).to eq("/a  b/ü")
    expect(described_class.parse("spikey --save d --to ab").error).to eq(:flag_after)
    expect(described_class.parse("spikey --back --to ab").error).to eq(:usage)
    expect(described_class.parse("spikey --back --back").error).to eq(:usage)
    expect(described_class.parse("spikey --to ab --from /x").error).to eq(:usage)
  end

  it "expands ~ and a relative path from the session's working folder" do
    Dir.mktmpdir do |dir|
      with_env("HOME" => dir) { expect(described_class.expand("~/x y", cwd: nil)).to eq([File.join(dir, "x y"), nil]) }
      expect(described_class.expand("a/b", cwd: dir)).to eq([File.join(dir, "a/b"), nil])
      expect(described_class.expand("/abs", cwd: nil)).to eq(["/abs", nil])
      expect(described_class.expand("a", cwd: File.join(dir, "gone")).last).to start_with("not done: the session's working folder")
      expect(described_class.expand("~no-such-user-zz/x", cwd: dir).last).to eq("not done: no user named no-such-user-zz here (~no-such-user-zz)")
    end
  end
end
