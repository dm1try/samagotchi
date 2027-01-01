# frozen_string_literal: true

require "digest"
require "fileutils"
require_relative "atomic_file"

module Samagotchi
  # The whole output of a tool call ToolRunner cut (ToolOutputCut's
  # :head_tail_file and :head_file), saved in the session's folder, tool_output/
  # (sessions/<id>/tool_output/; not output/, the session's reply outbox),
  # so the model reads or rg's it instead of running the command again.
  #
  # The name comes from the content (<tool>-<sha256[0,12]>.txt): the same
  # output gives the same path, so the cut text is the same each time
  # (loop-guard's repeat check, the prompt cache). The files go with the
  # session folder; a session keeps its newest MAX_FILES.
  #
  # CUT_DIR beside them holds the outputs chi took out of the context
  # (LLMContextCut): the pointer the model reads instead names the file, so
  # none of these is pruned.
  module ToolOutputFiles
    DIR = "tool_output"
    CUT_DIR = File.join(DIR, "cut").freeze
    MAX_FILES = 50
    # The longest line of a wrapped text (#wrap).
    WRAP_CHARS = 500
    # One line of it, only while more than WRAP_CHARS of the line are left:
    # up to the last space that fits (it becomes the newline), else that
    # many chars.
    WRAP = /\G(?=[^\n]{#{WRAP_CHARS + 1}})(?:([^\n]{1,#{WRAP_CHARS}}) |([^\n]{#{WRAP_CHARS}}))/
    private_constant :WRAP

    # Where a saved output is, and its size.
    Saved = Data.define(:path, :bytes, :lines)

    module_function

    # @param session_dir [String] the session's folder (Session.session_dir)
    # @param text [String] the output, saved byte for byte
    # @param tool [String] the tool's name, the file name's start
    # @return [Saved]
    # @raise [SystemCallError] when it can't be written
    def save(session_dir, text, tool:)
      saved = planned(session_dir, text, tool: tool)
      # Already there (the same output again): newest now, not rewritten.
      write(saved, text) || FileUtils.touch(saved.path)
      prune(File.dirname(saved.path))
      saved
    end

    # #save for an output chi takes out of the context: in CUT_DIR, kept as
    # long as the session.
    # @return [Saved]
    # @raise [SystemCallError] when it can't be written
    def save_cut(session_dir, text, tool:)
      planned_cut(session_dir, text, tool: tool).tap { |saved| write(saved, text) }
    end

    # Where #save would put +text+, and its size, with nothing written: the
    # cut checks its gap line fits before anything is saved.
    # @return [Saved]
    def planned(session_dir, text, tool:, dir: DIR)
      path = File.join(session_dir, dir, "#{file_tool(tool)}-#{Digest::SHA256.hexdigest(text)[0, 12]}.txt")
      Saved.new(path: path, bytes: text.bytesize, lines: line_count(text))
    end

    # Where #save_cut would put +text+.
    # @return [Saved]
    def planned_cut(session_dir, text, tool:) = planned(session_dir, text, tool: tool, dir: CUT_DIR)

    # Writes +text+ at +saved+'s path; false when it is there already (the
    # name is the content's; an empty one, cut short, is written again).
    def write(saved, text)
      return false if File.size?(saved.path)

      FileUtils.mkdir_p(File.dirname(saved.path))
      AtomicFile.write(saved.path, text)
      true
    end
    private_class_method :write

    # The lines a text has, a last line with no newline counted.
    def line_count(text)
      text.count("\n") + (text.empty? || text.end_with?("\n") ? 0 : 1)
    end

    # +text+ with each line longer than WRAP_CHARS broken at a space, the
    # others as they are: a page's text can be one line, which read (by
    # line numbers) and rg can't take a part of.
    def wrap(text)
      text.each_line.map { |line| line.length > WRAP_CHARS ? line.gsub(WRAP) { "#{$1 || $2}\n" } : line }.join
    end

    # The number of the line of +wrapped+ (#wrap of +text+) that holds
    # +text+'s char +at+.
    def wrapped_line_at(text, wrapped, at)
      number = 0
      from = 0
      wrapped.each_line do |line|
        number += 1
        from += line.delete_suffix("\n").length
        # The char the newline stands for; none where a word was broken.
        from += 1 if [" ", "\n"].include?(text[from])
        break if from > at
      end
      number
    end

    # A tool name safe in a file name (a plugin's or an MCP tool's).
    def file_tool(tool)
      name = tool.to_s.downcase.gsub(/[^a-z0-9_-]/, "_")
      name.empty? ? "tool" : name
    end

    # Keeps the newest MAX_FILES files of +dir+, by mtime.
    def prune(dir)
      files = Dir.glob(File.join(dir, "*.txt"))
      return if files.size <= MAX_FILES

      files.sort_by { |f| [-File.mtime(f).to_f, f] }.drop(MAX_FILES).each { |f| FileUtils.rm_f(f) }
    end
  end
end
