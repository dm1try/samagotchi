# frozen_string_literal: true

require "rubocop"
# Not rubocop/rspec/support: it includes CopHelper in every example group of
# the run, whose #registry shadows the specs' own let(:registry).
require "rubocop/rspec/cop_helper"
require "rubocop/rspec/expect_offense"
require "rubocop/rspec/shared_contexts"
require_relative "../../rubocop/samagotchi"

RSpec.describe RuboCop::Cop::Samagotchi::BothKeyRead do
  include CopHelper
  include RuboCop::RSpec::ExpectOffense

  include_context "config"

  let(:ruby_version) { 3.3 } # .rubocop.yml's TargetRubyVersion

  def message(receiver, key) = format(described_class::MSG, receiver: receiver, key: key)

  it "flags a symbol and a string read of one key, in either order" do
    expect_offense(<<~RUBY)
      (m[:role] || m["role"]).to_s
       ^^^^^^^^ #{message("m", "role")}
      body["prompt"] || body[:prompt]
      ^^^^^^^^^^^^^^ #{message("body", "prompt")}
      list[0][:id] || list[0]["id"]
      ^^^^^^^^^^^^ #{message("list[0]", "id")}
    RUBY
  end

  it "flags each pair of a longer chain, whatever is between" do
    expect_offense(<<~RUBY)
      m[:a] || m["a"] || m[:b] || m["b"]
      ^^^^^ #{message("m", "a")}
                         ^^^^^ #{message("m", "b")}
      m[:a] || (m[:b] || m["a"])
      ^^^^^ #{message("m", "a")}
    RUBY
  end

  it "takes a tag with a reason, on the line or the one above" do
    expect_no_offenses(<<~RUBY)
      change[:add] || change["add"] # both-keys: strings after a reload
      # both-keys: a plugin's item, either key type
      item[:text] || item["text"]
    RUBY
  end

  it "takes no tag without a reason, nor one two lines up" do
    expect_offense(<<~RUBY)
      m[:a] || m["a"] # both-keys:
      ^^^^^ #{message("m", "a")}
      # both-keys: too far

      m[:b] || m["b"]
      ^^^^^ #{message("m", "b")}
    RUBY
  end

  it "leaves another hash, another key, one key type and the helper forms alone" do
    expect_no_offenses(<<~RUBY)
      a[:k] || b["k"]
      a[:k] || a["j"]
      a["k"] || a["j"] || a["k"]
      a[key] || a[key.to_s]
      a.key?(:k) ? a[:k] : a["k"]
      a[:k] && a["k"]
    RUBY
  end
end
