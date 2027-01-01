# frozen_string_literal: true

module PhoneShortcut
  # Walks the steps of a Shortcut before it is written: blocks open and close,
  # each variable is set on EVERY way to where it is used, every request is one
  # of the recipe's, its answer is kept, and no "is" compares a value without a
  # type (Shortcuts stops there with an error).
  class Check
    # How many middles (menu cases, Otherwise) a block may have.
    BLOCKS = { "choosefrommenu" => 1.., "conditional" => 0..1, "repeat.each" => 0..0, "repeat.count" => 0..0 }.freeze
    PLAIN = %w[gettext comment setvariable dictatetext ask speaktext showresult exit format.date text.replace text.split
               getitemfromlist choosefromlist downloadurl].freeze
    ASK = { "prompt" => "*", "reply_for" => "voice", "request_id" => "*" }.freeze
    HEADERS = { "Content-Type" => "application/json", "Authorization" => "Bearer *" }.freeze

    # Address ("*" is a variable) => how often, and its body (nil: a GET).
    def self.requests(new_toolkit)
      { "*/api/sessions" => [2, ASK.merge({ "toolkit" => new_toolkit }.compact)], "*/api/sessions/last/ask" => [2, ASK],
        "*/api/sessions/*/ask" => [2, ASK], "*/api/sessions/summaries?limit=30&tests=0&delegates=0" => [1, nil],
        "*/api/sessions/*/wait" => [1, { "token" => "*" }] }
    end

    # Each action as [its short name, its parameters].
    def self.actions(file)
      file["WFWorkflowActions"].map { |action| [action["WFWorkflowActionIdentifier"].delete_prefix("is.workflow.actions."), action["WFWorkflowActionParameters"]] }
    end

    # A text field with "*" for each variable.
    def self.plain(text) = text.is_a?(String) ? text : text.dig("Value", "string").gsub(Builder::MARK, "*")

    # A dictionary field (headers, a JSON body) as a Hash of such texts.
    def self.pairs(field)
      field.to_h.dig("Value", "WFDictionaryFieldValueItems").to_a.to_h { |item| [plain(item["WFKey"]), plain(item["WFValue"])] }
    end

    # Whether an If's value is read as Text.
    def self.typed?(row) = row.dig("WFInput", "Variable", "Value", "Aggrandizements").to_a.last.to_h["CoercionItemClass"] == Builder::AS_TEXT.last

    def initialize(file, new_toolkit: nil)
      @actions = self.class.actions(file)
      @questions = file["WFWorkflowImportQuestions"]
      @expected = self.class.requests(new_toolkit)
      @problems = []
    end

    # @return [Array<String>] what is wrong; empty: nothing
    def problems
      at, = walk(0, [], nil)
      bad(at, "steps after the last block") unless at == @actions.size
      count_requests
      asked = @questions.map { |question| @actions.dig(question["ActionIndex"], 1, "CustomOutputName") }
      bad(0, "the import questions fill #{asked}") unless asked == %w[Address Token]
      @problems
    end

    private

    def bad(at, text) = @problems << "step #{at} (#{@actions.dig(at, 0)}): #{text}"

    # Walks to the block's next middle or end. +known+: what is set by then on every way; nil: the Shortcut stopped.
    def walk(at, known, group)
      while at < @actions.size
        id, params = @actions[at]
        mode = params["WFControlFlowMode"]
        return [at, known] if mode&.positive? && params["GroupingIdentifier"] == group

        bad(at, "closes a block that isn't open") if mode&.positive?
        step(at, id, params, known || [])
        if mode&.zero?
          at, known = block(at, id, params, known)
        else
          known = id == "exit" ? nil : known&.+([params["UUID"], params["WFVariableName"]].compact)
          at += 1
        end
      end
      bad(at - 1, "a block never ends") if group
      [at, known]
    end

    def block(start, id, params, known)
      inside = id == "repeat.each" ? [*known, "Repeat Item"] : known
      at, way = walk(start + 1, inside, params["GroupingIdentifier"])
      ways = [way]
      cases = []
      while @actions.dig(at, 1, "WFControlFlowMode") == 1
        cases << @actions[at][1]["WFMenuItemTitle"]
        at, way = walk(at + 1, inside, params["GroupingIdentifier"])
        ways << way
      end
      bad(start, "#{cases.size} middles") unless BLOCKS.fetch(id, 0..0).cover?(cases.size)
      bad(start, "the menu's items and its cases differ") if id == "choosefrommenu" && cases != params["WFMenuItems"]
      # A repeat may run no time; a menu runs one of its cases; an If without Otherwise may be passed by.
      ways = [known] if id.start_with?("repeat")
      ways.shift if id == "choosefrommenu"
      ways << known if id == "conditional" && cases.empty?
      [at + 1, ways.compact.reduce(:&)&.+([@actions.dig(at, 1, "UUID")])]
    end

    def step(at, id, params, known)
      bad(at, "a step nobody expects") unless PLAIN.include?(id) || BLOCKS.key?(id)
      references(params) do |ref|
        bad(at, "#{ref["VariableName"] || ref["OutputName"]} isn't set on every way here") unless known.include?(ref["VariableName"] || ref["OutputUUID"])
      end
      rows = params.dig("WFConditions", "Value", "WFActionParameterFilterTemplates") || [params]
      untyped = rows.any? { |row| row["WFCondition"] == Builder::IS && !self.class.typed?(row) }
      bad(at, "\"is\" on a value without the type Text") if untyped
      request(at, params) if id == "downloadurl"
    end

    def references(value, &)
      case value
      when Array then value.each { |inner| references(inner, &) }
      when Hash
        yield value if value["OutputUUID"] || (value["VariableName"] && value["Type"])
        value.each_value { |inner| references(inner, &) }
      end
    end

    def request(at, params)
      url = self.class.plain(params["WFURL"])
      return bad(at, "an address that isn't the recipe's: #{url}") unless @expected.key?(url)

      body = @expected[url].last
      bad(at, "method #{params["WFHTTPMethod"]}") unless params["WFHTTPMethod"] == (body ? "POST" : "GET")
      bad(at, "headers") unless self.class.pairs(params["WFHTTPHeaders"]) == HEADERS
      bad(at, "the body isn't JSON") unless params["WFHTTPBodyType"] == (body && "JSON")
      bad(at, "body #{self.class.pairs(params["WFJSONValues"])}") unless self.class.pairs(params["WFJSONValues"]) == body.to_h
      _, kept = @actions[at + 1]
      bad(at, "its answer isn't kept in answer") if body && !(kept["WFVariableName"] == "answer" && kept.dig("WFInput", "Value", "OutputUUID") == params["UUID"])
    end

    def count_requests
      found = @actions.filter_map { |id, params| self.class.plain(params["WFURL"]) if id == "downloadurl" }.tally
      bad(0, "requests #{found}") unless found == @expected.transform_values(&:first)
    end
  end
end
