# frozen_string_literal: true

require_relative "../pages"

module Samagotchi
  module Pages
    # A stored page as text, for a terminal and a model: `chi page run`'s
    # summary of each block and `--format lines`, the whole page. One module
    # per block type (TYPES), each with #summary (a few lines) and #lines (all
    # of it); a type a page can hold has one here
    # (spec/pages_block_types_spec.rb). It reads what it is given (a Stored, a
    # stored block) and prints nothing.
    module TextForm
      # How much of a run's summary each block gets.
      TEXT_LINES = 3
      TEXT_CHARS = 240
      TABLE_ROWS = 3
      STDERR_LINES = 10
      BLANK = "—"
      # What starts a block's header in `--format lines`.
      HEADER = "== block "

      # A text block, its lines as the script wrote them.
      module Text
        module_function

        def summary(block)
          text = block["text"].to_s
          lines = text.lines.map(&:chomp)
          shown = lines.first(TEXT_LINES).join("\n")
          cut = lines.size > TEXT_LINES || shown.size > TEXT_CHARS
          shown = shown[0, TEXT_CHARS]
          first, *rest = shown.split("\n", -1)
          ["- text: #{first}#{" …" if cut && rest.empty?}", *rest.each_with_index.map do |line, i|
            "    #{line}#{" …" if cut && i == rest.size - 1}"
          end]
        end

        def lines(block) = block["text"].to_s.split("\n", -1)
      end

      # A table: its labels, a line per row, its total.
      module Table
        module_function

        def summary(block)
          columns = Array(block["columns"])
          rows = Array(block["rows"])
          dropped = block["dropped"].to_i
          head = "- table, #{rows.size} rows#{" (#{dropped} dropped)" unless dropped.zero?}, columns: " \
                 "#{columns.map { |c| c["label"] }.join(", ")}"
          line = ->(cells) { columns.each_with_index.map { |c, i| TextForm.cell(cells[i], c["format"]) }.join(" | ") }
          [head, *rows.first(TABLE_ROWS).map { |cells| "    #{line.call(cells)}" },
           *("    total: #{line.call(block["total"])}" if block["total"])]
        end

        def lines(block)
          columns = Array(block["columns"])
          row = ->(cells) { columns.each_with_index.map { |c, i| TextForm.line_cell(TextForm.cell(cells[i], c["format"])) }.join(" | ") }
          dropped = block["dropped"].to_i
          [columns.map { |c| TextForm.line_cell(c["label"]) }.join(" | "), *Array(block["rows"]).map(&row),
           *("total: #{row.call(block["total"])}" if block["total"]), *("(#{dropped} rows dropped)" unless dropped.zero?)]
        end
      end

      # A walk: its title, a line per step.
      module Walk
        module_function

        def summary(block)
          [%(- walk: #{block.dig("data", "title").to_s.inspect}, #{Array(block.dig("data", "steps")).size} steps)]
        end

        def lines(block)
          data = block["data"] || {}
          steps = Array(data["steps"]).map do |step|
            if step.is_a?(Hash)
              step.values.map { |v| TextForm.line_cell(v.is_a?(String) ? v : JSON.generate(v)) }.join(" | ")
            else
              step.to_s
            end
          end
          ["walk: #{data["title"]}", *steps]
        end
      end

      # A stored block's type => its text form.
      TYPES = { "text" => Text, "table" => Table, "walk" => Walk }.freeze

      module_function

      # The summary's form of a cell: :money as $0.0000, :count as 1.2k / 3.4M,
      # nil as —, anything else as it is. A number rounds halves up in whole
      # units, the arithmetic of page_table_model.js, so both print the same
      # text (spec/fixtures/page_cell_cases.json runs on both).
      def cell(value, format)
        return BLANK if value.nil?
        return value.to_s unless value.is_a?(Numeric)

        case format
        when "money" then money(value)
        when "count" then count(value)
        else plain(value)
        end
      end

      def money(value)
        whole, rest = (value.abs * 10_000).round.divmod(10_000)
        "$#{"-" if value.negative?}#{whole}.#{rest.to_s.rjust(4, "0")}"
      end

      # The float divisors matter: an Integer divided by 100 loses the half.
      def count(value)
        size = value.abs
        return plain(value) if size < 1000

        tenths, unit = size < 1_000_000 ? [(size / 100.0).round, "k"] : [(size / 100_000.0).round, "M"]
        whole, tenth = tenths.divmod(10)
        "#{"-" if value.negative?}#{whole}#{".#{tenth}" unless tenth.zero?}#{unit}"
      end

      # A number with no format: a whole Float without its .0, as JS prints it.
      def plain(value)
        return value.to_s if value.is_a?(Integer) || !value.finite? || value != value.floor

        value.to_i.to_s
      end

      # A cell as `--format lines` prints it: one line, `\` and `|` escaped,
      # so a `|` in a cell never reads as another column.
      def line_cell(text)
        text.to_s.gsub(/[\r\n]+/, " ").gsub(/[\\|]/) { |c| "\\#{c}" }
      end

      # A block's few lines in `chi page run`'s summary.
      # @param block [Hash] as stored
      # @return [Array<String>]
      def summary(block)
        type = TYPES[block["type"]]
        type ? type.summary(block) : ["- #{block["type"]} (this chi doesn't print it)"]
      end

      # A block in full, without its header (`--format lines`).
      # @param block [Hash] as stored
      # @return [Array<String>]
      def block_lines(block)
        type = TYPES[block["type"]]
        type ? type.lines(block) : [unknown(block)]
      end

      # A block of a type this chi doesn't know (a newer chi's), in one line.
      def unknown(block) = "(a #{block["type"]} block this chi doesn't print)"

      # The stored page as lines, uncut (`--format lines`): what a model reads
      # in parts (a tool's saved output, by start_line) where the one-line
      # JSON can't be. The name and title, when it ran (and the params of that
      # run, if any, then the failure since, if any, with the last lines of the
      # failed run's stderr), then `== block N: type` before each block: a
      # text's lines as they are; a table's labels, one row a line (cells as
      # the summary formats them, `|` between, a newline in a cell as a space,
      # `\` and `|` in a cell as `\\` and `\|`) and the total; a walk's title
      # and one step a line. A block's line that starts with `== block ` gets a
      # `\` before it, so no block forges a header.
      # @param page [Pages::Stored]
      # @param stderr [String, nil] a failed run's stderr (its tail follows the error)
      # @return [Array<String>]
      def lines(page, stderr: nil)
        head = [%(page #{page.name}: #{page.title.to_s.inspect}), "ran_at: #{page.ran_at || "never"}"]
        pline = params_line(page)
        head << pline if pline
        error = page.error
        if error
          head << "error: #{"line #{error.line}: " if error.line}#{error.message.to_s.gsub(/[\r\n]+/, " ")}"
          head.concat(stderr_tail(stderr.to_s).map { |line| "  #{line}" })
        end
        blocks = Array(page.blocks).each_with_index.flat_map do |block, i|
          ["#{HEADER}#{i + 1}: #{block["type"]}", *block_lines(block).map { |line| line.start_with?(HEADER) ? "\\#{line}" : line }]
        end
        head + blocks
      end

      # The summary's params line, the same in `--format text` (after the head
      # line) and `--format lines` (after `ran_at:`): one `name=value` per
      # param with its choice values in brackets, joined ", ". nil when the
      # stored page has no params.
      # @param page [Pages::Stored]
      # @return [String, nil]
      def params_line(page)
        params = page.params
        return nil if params.nil? || params.empty?

        parts = params.map do |param|
          values = Array(param["choices"]).map { |choice| choice["value"] }.join(", ")
          "#{param["name"]}=#{param["value"]} (#{values})"
        end
        "params: #{parts.join(", ")}"
      end

      # The last non-empty lines of a run's stderr, as a failure prints them.
      def stderr_tail(text)
        text.lines.map(&:chomp).reject(&:empty?).last(STDERR_LINES)
      end
    end
  end
end
