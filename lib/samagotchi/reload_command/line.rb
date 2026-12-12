# frozen_string_literal: true

require_relative "../cache_confirm"
require_relative "../shown_text"

module Samagotchi
  class ReloadCommand
    # What a /reload line asks for (hot reload B), read off the raw words
    # after the command's name. A path (after --from or --save) is always
    # the last thing on the line: it is taken off the line to its end,
    # before anything else is split, and never through CacheConfirm.split
    # (a folder named -y, or with two spaces in its name, stays as typed).
    # +form+:
    #   :list_all   bare /reload: every bundle with a plugin
    #   :installed  /reload NAME (plan A): what is installed; a --yes,
    #               with or without a hash after it, is read as nothing
    #               (it never skips the question)
    #   :from       /reload NAME --from PATH: a trial from a bundle folder
    #   :back       /reload NAME --back
    #   :to         /reload NAME --to HASH [--yes]: a kept version; --yes
    #               applies it without asking (the line a question names)
    #   :save       /reload NAME [--to HASH] --save DIR
    #   :list       /reload NAME --list
    #   :out        /reload NAME --out [--yes]: a test bundle taken out;
    #               --yes applies it without asking (its question's line)
    # +error+ is set (and nothing else matters) for a line that is none of
    # these: ReloadCommand answers it as written.
    class Line < Data.define(:form, :name, :path, :prefix, :yes, :error)
      def initialize(form: nil, name: nil, path: nil, prefix: nil, yes: false, error: nil) = super

      # Unicode format characters (direction overrides, zero-width ones),
      # line and paragraph separators, and any space but a plain one (a
      # no-break space before "--yes" would pass the flag-after check).
      UNSEEN = ShownText::UNSEEN

      # The words of a line that isn't one of the forms, by what is wrong.
      ERRORS = {
        usage: "usage: /reload [NAME [--from PATH | --back | --to HASH [--yes] | [--to HASH] --save DIR | --list | " \
               "--out [--yes]]]",
        hash: "--to takes the first letters of a kept version's hash (0-9, a-f): /reload NAME --list shows them",
        yes: "--yes goes only with --to HASH or --out (the line a question names)",
        no_path: "--from and --save take a folder: /reload NAME --from PATH",
        control: "not done: a path is the last thing on the line, on one line (it holds a newline or another control character)",
        unseen: "not done: the path holds a character you can't see or that looks like a space (a line or paragraph " \
                "separator, a direction mark, a no-break space): type it with plain spaces",
        flag_after: "not done: flags go before the path; a path is the last thing on the line"
      }.freeze

      # The flags a path ends the line after.
      PATH_FLAGS = %w[--from --save].freeze
      # A line's flags that take no word.
      FLAGS = %w[--back --list --out].freeze

      # @param args [String] what follows /reload, as typed (only the
      #   line's ends were trimmed on the way)
      # @return [Line]
      def self.parse(args)
        text = args.to_s.sub(/\A\s+/, "")
        return new(form: :list_all) if text.empty?

        tokens = []
        text.scan(/\S+/) { tokens << [Regexp.last_match(0), Regexp.last_match.begin(0)] }
        # A --yes before the name counts as one after it (A2: `/reload
        # --yes NAME`).
        yes = CacheConfirm::YES_FLAGS.include?(tokens.first.first.downcase) && tokens.shift
        return new(error: :usage) if tokens.empty?

        name = tokens.shift.first
        return new(error: :usage) if name.start_with?("-") || name.match?(%r{[/\\\0]}) || %w[. ..].include?(name)

        read_flags(name, text, tokens, yes ? { "--yes" => true } : {})
      end

      # The words after NAME, in order; a path flag takes the rest of the
      # line.
      def self.read_flags(name, text, tokens, seen)
        until tokens.empty?
          word, at = tokens.shift
          flag = word.downcase
          if PATH_FLAGS.include?(flag)
            path = text[(at + word.length)..].sub(/\A[ \t]+/, "")
            return path_line(name, flag, path, seen)
          elsif FLAGS.include?(flag) || flag == "--to"
            return new(error: :usage) if seen.key?(flag)

            seen[flag] = flag == "--to" ? tokens.shift&.first : true
          elsif CacheConfirm::YES_FLAGS.include?(flag)
            seen["--yes"] = true
          # A hash after --yes, read only beside a name (A2's form, which
          # B reads as plain /reload NAME).
          elsif seen.key?("--yes") && seen.size == 1 && word.match?(/\A\h+\z/) && tokens.empty?
            seen["--yes"] = word
          else
            return new(error: :usage)
          end
        end
        flags_line(name, seen)
      end
      private_class_method :read_flags

      def self.flags_line(name, seen)
        return new(form: :installed, name: name) if seen.empty? || seen.keys == ["--yes"]
        return new(error: :yes) if seen.key?("--yes") && !seen.key?("--to") && !seen.key?("--out")
        return new(form: :out, name: name, yes: seen.key?("--yes")) if seen.key?("--out") && (seen.keys - %w[--out --yes]).empty?
        return new(error: :usage) if seen.size > 1 && !(seen.keys - %w[--to --yes]).empty?

        if seen.key?("--to")
          hash = to_hash(seen["--to"]) or return new(error: :hash)
          return new(form: :to, name: name, prefix: hash, yes: seen.key?("--yes"))
        end
        new(form: seen.key?("--back") ? :back : :list, name: name)
      end
      private_class_method :flags_line

      # --from PATH (alone) or [--to HASH] --save DIR.
      def self.path_line(name, flag, path, seen)
        return new(error: :no_path) if path.strip.empty?
        return new(error: :control) if path.match?(/[[:cntrl:]]/)
        return new(error: :unseen) if path.match?(UNSEEN)
        return new(error: :flag_after) if path.match?(/(\A|\s)--/)
        return new(error: :yes) if seen.key?("--yes")
        return new(form: :from, name: name, path: path) if flag == "--from" && seen.empty?
        return new(error: :usage) unless flag == "--save" && (seen.empty? || seen.keys == ["--to"])

        hash = nil
        if seen.key?("--to")
          hash = to_hash(seen["--to"]) or return new(error: :hash)
        end

        new(form: :save, name: name, path: path, prefix: hash)
      end
      private_class_method :path_line

      # A typed path as a full one, for --from and --save alike: `~` and
      # `~/…` are the worker's user's home folder, a relative path is taken
      # from the session's working folder (never the process's own: a
      # worker whose folder was gone kept its starter's).
      # @param cwd [String, nil] the session's working_directory
      # @return [Array(String, nil)] [the full path, nil] or [nil, why not]
      def self.expand(path, cwd:)
        if path.start_with?("~")
          user = path[1..].split("/", 2).first.to_s
          begin
            return [File.expand_path(path), nil]
          rescue ArgumentError
            return [nil, "not done: no user named #{user} here (~#{user})"]
          end
        end
        return [File.expand_path(path), nil] if path.start_with?("/")
        return [File.expand_path(path, cwd), nil] if cwd && !cwd.empty? && File.directory?(cwd)

        [nil, "not done: the session's working folder#{" (#{cwd})" unless cwd.to_s.empty?} is gone, so a relative path " \
              "means nothing: give a full path"]
      end

      # A --to word as a hash prefix (downcased), nil when it isn't hex.
      def self.to_hash(word) = word&.match?(/\A\h{1,64}\z/) ? word.downcase : nil
      private_class_method :to_hash
    end
  end
end
