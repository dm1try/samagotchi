# frozen_string_literal: true

require "json"
require "net/http"
require_relative "check"

module PhoneShortcut
  # A small interpreter of the steps this tool writes, to try their flow against
  # a chi web. It is NOT Apple's Shortcuts: it follows our reading of each step,
  # so it can't show that Shortcuts reads the file the same way. A step it
  # doesn't know stops it.
  class Simulator
    class Stop < StandardError
    end

    attr_reader :spoken, :shown, :sent

    # +answers+: what the person types or says, in order; +menu+ and +choose+ (a block over the list) their picks.
    # +fault+: gets the path and the real request, and returns what the shortcut sees.
    def initialize(file, address:, token:, menu:, answers:, choose: nil, fault: nil)
      @actions = Check.actions(file).map { |id, params| [id, params.dup] }
      file["WFWorkflowImportQuestions"].zip([address, token]) { |q, text| @actions[q["ActionIndex"]][1][q["ParameterKey"]] = text }
      @menu = menu
      @answers = answers.dup
      @choose = choose
      @fault = fault
      @vars = {}
      @spoken = []
      @shown = []
      @sent = []
    end

    def run
      walk(0, @actions.size)
      self
    rescue Stop
      self
    end

    def answer = @vars["answer"]

    private

    def walk(from, to)
      at = from
      while at < to
        id, params = @actions[at]
        if params["WFControlFlowMode"] == 0
          marks = (at...to).select { @actions[_1][1]["GroupingIdentifier"] == params["GroupingIdentifier"] }
          results = blocks(id, params, marks)
          @vars[@actions[marks.last][1]["UUID"]] = results
          at = marks.last + 1
        else
          @last = one(id, params)
          @vars[params["UUID"]] = @last if params["UUID"]
          at += 1
        end
      end
    end

    def blocks(id, params, marks)
      first, *middles, last = marks
      case id
      when "choosefrommenu"
        at = middles.index { @actions[_1][1]["WFMenuItemTitle"] == @menu } or raise "no menu item #{@menu}"
        walk(middles[at] + 1, middles[at + 1] || last)
      when "conditional"
        middle = middles.first
        if true_for?(params) then walk(first + 1, middle || last)
        elsif middle then walk(middle + 1, last)
        end
      when "repeat.count" then params["WFRepeatCount"].times { walk(first + 1, last) }
      when "repeat.each"
        Array(read(params["WFInput"])).map do |item|
          @vars["Repeat Item"] = item
          walk(first + 1, last)
          @last
        end
      end
    end

    def true_for?(params)
      table = params.dig("WFConditions", "Value")
      return row?(params) unless table

      rows = table["WFActionParameterFilterTemplates"]
      table["WFActionParameterFilterPrefix"].zero? ? rows.any? { row?(_1) } : rows.all? { row?(_1) }
    end

    # As this Mac's WFConditionalAction decides (docs/testing.md): "is" on a value with no type stops with an error.
    def row?(row)
      value = read(row["WFInput"]["Variable"])
      return !(value.nil? || value.to_s.empty?) if row["WFCondition"] == 100

      raise "missingOperator" unless Check.typed?(row)

      value.to_s == row["WFConditionalActionString"]
    end

    def one(id, params)
      case id
      when "comment" then nil
      when "gettext" then text(params["WFTextActionText"])
      when "dictatetext", "ask" then @answers.shift or raise Stop
      when "setvariable" then @vars[params["WFVariableName"]] = read(params["WFInput"])
      when "format.date" then Time.now.strftime("%Y%m%d%H%M%S%L").tap { raise "format" unless params["WFDateFormat"] == "yyyyMMddHHmmssSSS" }
      when "text.replace" then text(params["WFInput"]).gsub(Regexp.new(params["WFReplaceTextFind"]), "")
      when "text.split" then read(params["text"]).to_s.split(params["WFTextCustomSeparator"])
      when "getitemfromlist" then read(params["WFInput"]).last.tap { raise "item" unless params["WFItemSpecifier"] == "Last Item" }
      when "choosefromlist" then @choose.call(read(params["WFInput"])) or raise Stop
      when "speaktext" then text(params["WFText"]).tap { @spoken << _1 }
      when "showresult" then text(params["Text"]).tap { @shown << _1 }
      when "exit" then raise Stop
      when "downloadurl" then request(params)
      else raise "the simulator doesn't know #{id}"
      end
    end

    def read(token)
      ref = token["Value"]
      value = ref["Type"] == "CurrentDate" ? Time.now : @vars[ref["VariableName"] || ref["OutputUUID"]]
      ref["Aggrandizements"].to_a.each do |step|
        value = value.is_a?(Hash) ? value[step["DictionaryKey"]] : nil if step["DictionaryKey"]
        value = value&.to_s if step["CoercionItemClass"] == "WFStringContentItem"
      end
      value
    end

    def text(field)
      return field.to_s unless field.is_a?(Hash)

      at = -1
      refs = field["Value"]["attachmentsByRange"].to_h
      field["Value"]["string"].gsub(/./m) do |char|
        at += 1
        char == Builder::MARK ? read({ "Value" => refs.fetch("{#{at}, 1}") }).to_s : char
      end
    end

    def pairs(field) = field.to_h.dig("Value", "WFDictionaryFieldValueItems").to_a.to_h { [text(_1["WFKey"]), text(_1["WFValue"])] }

    def request(params)
      uri = URI(text(params["WFURL"]))
      get = params["WFHTTPMethod"] == "GET"
      call = (get ? Net::HTTP::Get : Net::HTTP::Post).new(uri, pairs(params["WFHTTPHeaders"]))
      call.body = JSON.generate(pairs(params["WFJSONValues"])) unless get
      @sent << [uri.path, call.body && JSON.parse(call.body)]
      # Shortcuts gives an HTTP error's body too; 60 s is its own limit.
      real = -> { JSON.parse(Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", read_timeout: 60) { _1.request(call) }.body) }
      @fault ? @fault.call(uri.path, real) : real.call
    end
  end
end
