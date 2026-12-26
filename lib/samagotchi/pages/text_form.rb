# frozen_string_literal: true

require "shellwords"
require_relative "../pages"

module Samagotchi
  module Pages
    # A stored page as text, for a terminal and a model: `chi page run`'s
    # summary of each block, `--format lines`, the whole page, and `chi page
    # show`'s tree. One module per block type (TYPES), each with #summary (a
    # few lines), #lines (all of it) and #node (its place in the tree, what it
    # holds and not the content); a type a page can hold has one here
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
      # How much of a text's first line its node shows, the ellipsis counted.
      GIST_CHARS = 60
      # A column key a node prints bare; any other goes through inspect.
      BARE_KEY = /\A[A-Za-z0-9_.-]+\z/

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

        def node(block, number)
          lines = lines(block)
          gist = TextForm.one_line(lines.find { |line| !line.strip.empty? })
          gist = "#{gist[0, GIST_CHARS - 1]}…" if gist.size > GIST_CHARS
          ["#{number} text   #{lines.size} #{lines.size == 1 ? "line" : "lines"}: #{gist.inspect}"]
        end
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

        def node(block, number)
          columns = Array(block["columns"])
          dropped = block["dropped"].to_i
          ["#{number} table  #{Array(block["rows"]).size} rows, #{columns.size} columns" \
           "#{", total" if block["total"]}#{", #{dropped} dropped" unless dropped.zero?}",
           "         columns: #{columns.map { |c| column(c) }.join(" | ")}"]
        end

        def column(column)
          key = column["key"].to_s
          [BARE_KEY.match?(key) ? key : key.inspect, column["label"].to_s.inspect, *(":#{column["format"]}" if column["format"]),
           *("(key)" if column["key_column"])].join(" ")
        end
      end

      # A walk: its title, a line per step.
      module Walk
        # A step's texts, in the order they print (InlineWidgets' walk step).
        STEP_TEXTS = %w[does sees behind next].freeze

        module_function

        def summary(block)
          [%(- walk: #{block.dig("data", "title").to_s.inspect}, #{Array(block.dig("data", "steps")).size} steps)]
        end

        def lines(block)
          data = block["data"] || {}
          steps = Array(data["steps"]).map { |step| step.is_a?(Hash) ? step_line(step) : step.to_s }
          ["walk: #{data["title"]}", "actors: #{Array(data["actors"]).join(", ")}", *steps]
        end

        # A step: its id, its actor, then what it has, each under its name.
        def step_line(step)
          cases = Array(step["cases"]).map { |item| "when #{item["when"]} goto #{item["goto"]}" }
          [step["id"], step["actor"], *STEP_TEXTS.filter_map { |name| "#{name}: #{step[name]}" if step[name] },
           *("cases: #{cases.join("; ")}" unless cases.empty?)].map { |text| TextForm.line_cell(text) }.join(" | ")
        end

        def node(block, number)
          data = block["data"] || {}
          ["#{number} walk   #{data["title"].to_s.inspect}: #{Array(data["steps"]).size} steps, " \
           "actors: #{TextForm.one_line(Array(data["actors"]).join(", "))}"]
        end
      end

      # A stored block's type => its text form.
      TYPES = { "text" => Text, "table" => Table, "walk" => Walk }.freeze

      module_function

      # How much of a session's id a :session cell shows.
      SESSION_CHARS = 8

      # The summary's form of a cell: :money as $0.0000, :count as 1.2k / 3.4M,
      # :session as the id's first characters, nil as —, anything else as it is. A number rounds halves up in whole
      # units, the arithmetic of page_table_model.js, so both print the same
      # text (spec/fixtures/page_cell_cases.json runs on both).
      def cell(value, format)
        return BLANK if value.nil?
        return value[0, SESSION_CHARS] if format == "session" && value.is_a?(String) && SESSION_ID.match?(value)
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

      # A number with no format, a Float as JS prints it: the same digits as
      # Ruby's (the shortest that read back), a whole one without its .0, and
      # an exponent only below 0.000001 and from 1e21 (Ruby's starts below
      # 0.0001 and at 1e16).
      def plain(value)
        return "0" if value.zero?

        digits, exponent = value.to_s.split("e")
        digits = digits.delete_suffix(".0")
        return digits unless exponent

        exponent = exponent.to_i
        return "#{digits}e#{"+" if exponent.positive?}#{exponent}" unless exponent.between?(-6, 20)

        sign = "-" if digits.delete_prefix!("-")
        digits = digits.delete(".")
        exponent.negative? ? "#{sign}0.#{"0" * (-exponent - 1)}#{digits}" : "#{sign}#{digits.ljust(exponent + 1, "0")}"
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
      # `\` and `|` in a cell as `\\` and `\|`) and the total; a walk's title,
      # its actors and one step a line, each part after the id and the actor
      # under its field's name. A block's line that starts with `== block ` gets a
      # `\` before it, so no block forges a header.
      # @param page [Pages::Stored]
      # @param stderr [String, nil] a failed run's stderr (its tail follows the error)
      # @return [Array<String>]
      def lines(page, stderr: nil)
        failure = error_line(page)
        head = [*title_lines(page), *params_line(page), *failure]
        head.concat(stderr_tail(stderr.to_s).map { |line| "  #{line}" }) if failure
        blocks = Array(page.blocks).each_with_index.flat_map do |block, i|
          ["#{HEADER}#{i + 1}: #{block["type"]}", *guarded_lines(block)]
        end
        head + blocks
      end

      # A block's lines as they stand under its header, none reading as one.
      def guarded_lines(block)
        block_lines(block).map { |line| line.start_with?(HEADER) ? "\\#{line}" : line }
      end

      # The page's name and title, and when its blocks were made.
      def title_lines(page)
        [%(page #{page.name}: #{page.title.to_s.inspect}), "ran_at: #{page.ran_at || "never"}"]
      end

      # @return [String, nil] the last run's failure in one line, nil without one
      def error_line(page)
        error = page.error
        return nil unless error

        "error: #{"line #{error.line}: " if error.line}#{error.message.to_s.gsub(/[\r\n]+/, " ")}"
      end

      # What the stored page shows, without its content (`chi page show
      # NAME`): the title and when it ran, the failure and the change since,
      # each param with its choices (the pressed one in brackets), a node per
      # block, the command that runs these choices and the one that opens a
      # block.
      # @param page [Pages::Stored]
      # @return [Array<String>]
      def tree(page)
        blocks = Array(page.blocks)
        [*title_lines(page), *error_line(page),
         *("changed: the script changed since this result was made" if page.changed?),
         *Array(page.params).map { |param| param_line(param) },
         *blocks.each_with_index.flat_map { |block, i| node(block, i + 1) },
         run_line(page), *("open: chi page show #{page.name} N" unless blocks.empty?)]
      end

      # Block +number+ in full under its node (`chi page show NAME N`).
      # @param page [Pages::Stored]
      # @param number [Integer] 1 to the page's number of blocks
      # @return [Array<String>]
      def opened(page, number)
        block = page.blocks.fetch(number - 1)
        [*title_lines(page), *error_line(page), *node(block, number), *guarded_lines(block)]
      end

      # A block in the tree: its number, type and what it holds.
      # @param block [Hash] as stored
      # @param number [Integer] its place on the page, 1 first
      # @return [Array<String>]
      def node(block, number)
        type = TYPES[block["type"]]
        type ? type.node(block, number) : ["#{number} #{block["type"]}   #{unknown(block)}"]
      end

      # A param in the tree: its value, then its label and its choices, the
      # one that is the value in brackets.
      def param_line(param)
        choices = Array(param["choices"]).map do |choice|
          value, label = choice.values_at("value", "label")
          text = value == label ? value : "#{value} #{label.to_s.inspect}"
          value == param["value"] ? "[#{text}]" : text
        end
        one_line("param #{param["name"]} = #{param["value"]}   #{param["label"]}: #{choices.join(" | ")}")
      end

      # The command that runs the page with its stored choices. Each value is
      # escaped: it is any text a script wrote, and a shell reads this line.
      def run_line(page)
        params = Array(page.params).map { |param| " #{param["name"]}=#{Shellwords.escape(one_line(param["value"]))}" }
        "run:  chi page run #{page.name}#{params.join}"
      end

      # +text+ with each control character as a space, so what a script wrote
      # never starts a line of its own.
      def one_line(text) = text.to_s.gsub(/[[:cntrl:]]/, " ")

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
