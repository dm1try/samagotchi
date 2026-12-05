# frozen_string_literal: true

require "fileutils"
require_relative "../pages"

module Samagotchi
  module Pages
    # Where pages live: the scripts (<config>/samagotchi/pages/NAME.rb), each
    # one's output (<state>/samagotchi/pages/NAME/output.json) and its lock
    # (<state>/samagotchi/pages/NAME.lock, beside the folder so a remove can
    # delete the folder while holding it). A failed run rewrites only the
    # error: the blocks of the last good run stay. Every path is built after
    # Pages.check_name!.
    module Store
      OUTPUT = "output.json"
      # How much of a failure's message is kept.
      MAX_MESSAGE = 2000

      module_function

      def output_dir(name) = File.join(Pages.state_dir, Pages.check_name!(name))
      def output_path(name) = File.join(output_dir(name), OUTPUT)
      def lock_path(name) = File.join(Pages.state_dir, "#{Pages.check_name!(name)}.lock")

      # @return [String, nil] the sha256 of NAME's script, nil when it has none
      def script_sha(name)
        path = Pages.script_path(name)
        File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
      end

      # @return [Stored] never ran when the output file is missing or unreadable
      def read(name)
        raw = read_raw(name)
        error = raw["error"]
        error = if error.is_a?(Hash) && error["message"].is_a?(String)
                  Failure.new(message: error["message"], line: error["line"].is_a?(Integer) ? error["line"] : nil,
                              at: string(error["at"]), script_sha: string(error["script_sha"]))
                end
        ran_at = string(raw["ran_at"])
        bundled = Pages.bundled(name)
        Stored.new(name: name, title: string(raw["title"]), blocks: ran_at && raw["blocks"].is_a?(Array) ? raw["blocks"] : [],
                   ran_at: ran_at, duration_ms: raw["duration_ms"].is_a?(Numeric) ? raw["duration_ms"] : nil,
                   script_sha: string(raw["script_sha"]), error: error, current_sha: script_sha(name),
                   bundle: bundled&.bundle, script: bundled ? bundled.path : Pages.user_script_path(name),
                   params: ran_at ? params_list(raw["params"]) : [])
      end

      # Every page by name: each script with a valid name in the pages
      # folder (a file whose name breaks the rule is skipped) and each page
      # an installed bundle ships (Bundled), one per name.
      # @return [Array<Stored>]
      def list
        (user_names | Pages::Bundled.all.map(&:name)).sort.map { |name| read(name) }
      end

      def user_names
        return [] unless File.directory?(Pages.scripts_dir)

        Dir.children(Pages.scripts_dir).filter_map do |file|
          name = file.delete_suffix(".rb")
          name if file.end_with?(".rb") && Pages.valid_name?(name) && File.file?(File.join(Pages.scripts_dir, file))
        end
      end

      # A good run: its blocks replace the last ones and the error is cleared.
      # +params+ is the run's declarations as stored (Pages::Params#data; []
      # for a script with none).
      # @raise [Refused] the output is over MAX_OUTPUT_BYTES
      # @return [Stored]
      def record_run(name, title:, blocks:, duration_ms:, script_sha:, params: [])
        stored = Stored.new(name: name, title: title, blocks: blocks, ran_at: now, duration_ms: duration_ms,
                            script_sha: script_sha, error: nil, current_sha: script_sha, params: params)
        json = JSON.generate(stored.to_json_hash)
        if json.bytesize > MAX_OUTPUT_BYTES
          raise Refused, format("the output is %<kb>.1f KB (at most %<max>d KB)", kb: json.bytesize / 1024.0,
                                                                                  max: MAX_OUTPUT_BYTES / 1024)
        end

        write(name, json)
        stored
      end

      # A failed run: the error is set; the last good run's blocks stay.
      # The one writer of a failure, for the runner (the script's) and the
      # launcher (a cut, a runner with no result) alike.
      # @return [Stored]
      def record_failure(name, message:, line:, script_sha:)
        # Scrubbed: a message with stray bytes (backtick output) would make
        # JSON.generate raise inside the runner's rescue and lose the error.
        message = Builder.text_of(message)
        message = "#{message[0, MAX_MESSAGE - 1]}…" if message.size > MAX_MESSAGE
        failure = Failure.new(message: message, line: line, at: now, script_sha: script_sha)
        stored = read(name).with(error: failure)
        write(name, JSON.generate(read_raw(name).merge("error" => failure.to_json_hash)))
        stored
      end

      # Runs the block holding NAME's lock (flock, non-blocking), with the
      # lock's io: Launch hands it to the runner, which then holds the lock
      # for as long as it lives (a killed launcher leaves a run that still
      # holds it).
      # @yieldparam lock [File]
      # @raise [Busy] another process holds it
      def locked(name)
        path = lock_path(name)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, File::RDWR | File::CREAT, 0o644) do |lock|
          raise Busy, name unless lock.flock(File::LOCK_EX | File::LOCK_NB)

          yield lock
        end
      end

      # Deletes NAME's script and output folder under its lock, then the lock.
      # Only the user's own script (Pages.user_script_path), never a
      # bundle's: with the user's NAME.rb gone, a bundle page it shadowed is
      # back, as never ran.
      # @raise [FromBundle] NAME is a bundle's page (no NAME.rb of the user's)
      # @raise [Missing] no script and no output
      # @raise [Busy] it is running
      def remove(name)
        script = Pages.user_script_path(name)
        bundled = Pages.bundled(name)
        raise FromBundle.new(name, bundled.bundle) if bundled
        raise Missing, name unless File.exist?(script) || File.exist?(output_dir(name))

        locked(name) do
          FileUtils.rm_f(script)
          FileUtils.rm_rf(output_dir(name))
          FileUtils.rm_f(lock_path(name))
        end
      end

      # The output file's identity (its inode): AtomicFile renames a new file
      # in for every write, so a run that wrote changes it, even within the
      # same second. nil when there is none.
      def file_id(name)
        File.stat(output_path(name)).ino
      rescue SystemCallError
        nil
      end

      # 0600 in a 0700 folder, every page: a page's blocks can hold what it
      # read (a query log, a turn's text), so only you read them.
      def write(name, json)
        dir = output_dir(name)
        FileUtils.mkdir_p(dir, mode: 0o700)
        File.chmod(0o700, dir)
        AtomicFile.write(output_path(name), json, perm: 0o600)
      end

      def remove_temporary_outputs(name)
        dir = output_dir(name)
        return unless File.directory?(dir)

        pattern = /\A#{Regexp.escape(OUTPUT)}\.\d+\.[0-9a-f]{8}\.tmp\z/
        Dir.children(dir).grep(pattern).each { |file| FileUtils.rm_f(File.join(dir, file)) }
      end

      def read_raw(name)
        raw = JSON.parse(File.read(output_path(name), encoding: Encoding::UTF_8))
        raw.is_a?(Hash) ? raw : {}
      rescue JSON::ParserError, SystemCallError, EncodingError
        {}
      end

      # The stored params: only the well-formed entries of a list (a missing,
      # non-list or empty one is []), so a corrupt or older file reads as no
      # params rather than breaking the page.
      def params_list(raw)
        return [] unless raw.is_a?(Array)

        raw.select { |entry| well_formed_param?(entry) }
      end

      def well_formed_param?(entry)
        return false unless entry.is_a?(Hash)
        return false unless entry["name"].is_a?(String) && entry["value"].is_a?(String)
        return false unless entry["choices"].is_a?(Array)
        return false unless entry["choices"].all? do |choice|
          choice.is_a?(Hash) && choice["value"].is_a?(String) && choice["label"].is_a?(String)
        end

        entry["label"].nil? || entry["label"].is_a?(String)
      end

      def string(value) = value.is_a?(String) ? value : nil

      def now = Time.now.utc.iso8601
    end
  end
end
