# frozen_string_literal: true

require "spec_helper"
require "samagotchi/gem_update"

RSpec.describe Samagotchi::GemUpdate do
  describe ".failure" do
    {
      "a gem that needs another Ruby" => [
        "ERROR:  Error installing probe:\n\tprobe-1.0.0 requires Ruby version >= 9.0. The current ruby version is 4.0.10.\n",
        "ERROR:  Error installing probe: probe-1.0.0 requires Ruby version >= 9.0. The current ruby version is 4.0.10."
      ],
      "no such gem file" => [
        "ERROR:  Could not find a valid gem '/tmp/none.gem' (>= 0) in any repository\n",
        "ERROR:  Could not find a valid gem '/tmp/none.gem' (>= 0) in any repository"
      ],
      "a server it can't reach" => [
        "ERROR:  Could not find a valid gem 'probe' (>= 0), here is why:\n          " \
        "Unable to download data from http://127.0.0.1:1/ - Connection refused\n",
        "ERROR:  Could not find a valid gem 'probe' (>= 0), here is why: " \
        "Unable to download data from http://127.0.0.1:1/ - Connection refused"
      ],
      "a folder that went away, with a backtrace" => [
        "ERROR:  While executing gem ... (Errno::ENOENT)\n    No such file or directory @ rb_check_realpath_internal - /g/gems/probe-1.0.0\n" \
        "\t/rb/lib/rubygems/installer.rb:300:in 'File.realpath'\n\t/rb/bin/gem:19:in '<main>'\n",
        "ERROR:  While executing gem ... (Errno::ENOENT) No such file or directory @ rb_check_realpath_internal - /g/gems/probe-1.0.0"
      ],
      "a cut .gem file, whose first line is no ERROR line" => [
        "Exception while verifying /tmp/cut.gem\nERROR:  While executing gem ... (Zlib::BufError)\n    buffer error\n" \
        "\t/rb/lib/rubygems/package.rb:500:in 'Zlib::GzipReader#read'\n",
        "ERROR:  While executing gem ... (Zlib::BufError) buffer error"
      ],
      "a backtrace right after the ERROR line" => [
        "ERROR:  While executing gem ... (RuntimeError)\n\t/rb/bin/gem:19:in '<main>'\n",
        "ERROR:  While executing gem ... (RuntimeError)"
      ],
      "a blank line before the reason" => [
        "ERROR:  Error installing probe:\n\n\tthe reason\n", "ERROR:  Error installing probe: the reason"
      ],
      "stdout's lines around the error" => [
        "Fetching probe-1.0.0.gem\nERROR:  Could not find a valid gem 'probe'\nParsing documentation for other\n1 gem installed\n",
        "ERROR:  Could not find a valid gem 'probe'"
      ],
      "no ERROR line: the last one" => ["one\nNo such file or directory - /rb/bin/gem\n\n", "No such file or directory - /rb/bin/gem"],
      "bytes that aren't valid text" => ["ERROR:  While executing gem ... (E)\n    no \xFF file\n", "ERROR:  While executing gem ... (E) no \uFFFD file"],
      "nothing printed" => ["", "gem install printed nothing"],
      "only blank lines" => ["\n \n", "gem install printed nothing"]
    }.each do |what, (output, said)|
      it("says #{what}") { expect(described_class.failure(output)).to eq(said) }
    end
  end
end
