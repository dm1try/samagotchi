# frozen_string_literal: true

require "rubocop"
# Not rubocop/rspec/support: it includes CopHelper in every example group of
# the run, whose #registry shadows the specs' own let(:registry).
require "rubocop/rspec/cop_helper"
require "rubocop/rspec/expect_offense"
require "rubocop/rspec/shared_contexts"
require_relative "../../rubocop/samagotchi"

RSpec.describe RuboCop::Cop::Samagotchi::RawThread do
  include CopHelper
  include RuboCop::RSpec::ExpectOffense

  include_context "config"

  let(:ruby_version) { 3.3 } # .rubocop.yml's TargetRubyVersion
  let(:message) { described_class::MSG }

  it "flags Thread.new, ::Thread.new, Thread.start and Thread.fork" do
    expect_offense(<<~RUBY)
      @thread = Thread.new { run_loop }
                ^^^^^^^^^^ #{message}
      ::Thread.new(queue) { |q| q.pop }
      ^^^^^^^^^^^^^^^^^^^ #{message}
      Thread.start { work }
      ^^^^^^^^^^^^ #{message}
      Thread.fork do
      ^^^^^^^^^^^ #{message}
        work
      end
    RUBY
  end

  it "allows a thread tagged thread-ok on its line or the line above" do
    expect_no_offenses(<<~RUBY)
      reader = Thread.new { out.read } # thread-ok: the child's stdout, joined below
      # thread-ok: a per-call watchdog, killed in the ensure
      watchdog = Thread.new do
        sleep 5
      end
    RUBY
  end

  it "flags a tag with no reason, and one two lines up" do
    expect_offense(<<~RUBY)
      Thread.new { work } # thread-ok:
      ^^^^^^^^^^ #{message}
      # thread-ok: too far up

      Thread.new { work }
      ^^^^^^^^^^ #{message}
    RUBY
  end

  it "leaves the helper and other classes' new alone" do
    expect_no_offenses(<<~RUBY)
      BackgroundThread.start("session-hub", area: :web, kind: :loop) { run_loop }
      Queue.new
      Samagotchi::Thread.new
      Thread.current.name = "x"
    RUBY
  end
end
