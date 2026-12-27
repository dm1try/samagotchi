# frozen_string_literal: true

require_relative "../memory_bundle/provenance"

module Samagotchi
  class BundleCommand
    # Which of a bundle's pages ask chi for text of the user's sessions
    # (PageCalls#reads_text?), and the words for it. A hint for the reader of
    # an install, no gate: a page is a Ruby script and can open the files
    # itself. So a script that isn't there or can't be read is no page here,
    # never an error.
    module PageText
      module_function

      # @return [Array<String>] the installed bundle's pages that read text
      def installed(name)
        provenance = MemoryBundle::Provenance.new(name: name)
        record = provenance.record
        record.nil? || record.error? ? [] : names(record.manifest.pages, provenance.scripts_dir)
      end

      # @param pages [Array<String>] a manifest's pages:
      # @param dir [String] the folder with the scripts
      # @return [Array<String>] the pages' names
      def names(pages, dir)
        pages.select { |file| reads?(File.join(dir, file)) }.map { |file| File.basename(file, ".rb") }
      end

      # The line for +names+; nothing for none.
      def say(stdout, names) = names.empty? ? nil : stdout.puts(line(names))

      # @return [String] the line for +names+, one or more
      def line(names)
        return "Page #{names.first}: this page reads text of your sessions" if names.one?

        "Pages #{names.join(", ")}: these pages read text of your sessions"
      end

      def reads?(path)
        require_relative "page_calls" # Prism and the page API: only for a bundle with pages
        PageCalls.new(File.read(path)).reads_text?
      rescue SystemCallError
        false
      end
    end
  end
end
