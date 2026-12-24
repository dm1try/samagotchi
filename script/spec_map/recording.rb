# frozen_string_literal: true

require "fileutils"

class SpecMap
  # What makes a run of the specs a recording: a folder for the part files
  # and the environment that puts the recorder (child.rb, rspec.rb) in every
  # Ruby process. For `script/spec-map record` (the whole suite) and
  # `script/affected-specs --run` (the specs the map has no row for).
  module Recording
    CHILD = File.expand_path("child.rb", __dir__)

    module_function

    # Whether +env+ is inside a recording already.
    def inside?(env) = !env["SPEC_MAP_DIR"].nil?

    # Yields a new folder for the part files under +root+'s tmp/; it is gone
    # when the block returns.
    def parts(root)
      dir = File.join(root, "tmp", "spec_map_parts-#{Process.pid}-#{Time.now.strftime("%Y%m%d%H%M%S%6N")}")
      FileUtils.mkdir_p(dir)
      yield dir
    ensure
      FileUtils.rm_rf(dir)
    end

    # What a recorded command starts with, beside +env+. RUBYOPT is set here,
    # outside the suite, so Bundler's unbundled env (chi bundle test's child)
    # keeps it.
    def env(dir, root:, env: ENV)
      rubyopt = env["RUBYOPT"].to_s.split.reject { |opt| opt.end_with?("/script/spec_map/child.rb") }
      { "SPEC_MAP_DIR" => dir, "SPEC_MAP_ROOT" => root, "SPEC_MAP_SPEC" => nil,
        "RUBYOPT" => [*rubyopt, "-r#{CHILD}"].join(" ") }
    end
  end
end
