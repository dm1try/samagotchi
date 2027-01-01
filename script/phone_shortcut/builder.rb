# frozen_string_literal: true

# Writes the actions of an Apple Shortcut, as its file holds them. Every method
# that makes something returns a reference (a "magic variable") to pass on.
require "digest"

module PhoneShortcut
  class Builder
    MARK = "\u{FFFC}" # stands for a variable inside a text
    IS = 4
    HAS_ANY_VALUE = 100

    AS_TEXT = %w[Coercion CoercionItemClass WFStringContentItem].freeze
    # What Shortcuts itself writes for a shortcut that takes no input.
    INPUTS = %w[App AppStoreApp Article Contact Date EmailAddress Folder GenericFile Image iTunesProduct Location DCMapsLink AVAsset PDF
                PhoneNumber RichText SafariWebPage String URL].map { "WF#{_1}ContentItem" }.freeze

    # The actions given a name of their own here, and what Shortcuts calls their result.
    OWN_NAMES = { "gettext" => "Text", "text.replace" => "Updated Text" }.freeze

    Ref = Data.define(:attachment)

    attr_reader :actions, :questions

    def initialize(name)
      @name = name
      @actions = []
      @questions = []
      @uuids = 0
    end

    def variable(name) = Ref.new({ "Type" => "Variable", "VariableName" => name })
    def now = Ref.new({ "Type" => "CurrentDate" })
    def repeat_item = variable("Repeat Item")

    # A value inside a dictionary, read where it is used (answer › status), and typed as Text: without
    # a type, Shortcuts' If has no "is" for it and stops with an error.
    def key_of(ref, key) = with(ref, %w[Coercion CoercionItemClass WFDictionaryContentItem], ["DictionaryValue", "DictionaryKey", key], AS_TEXT)

    def comment(text) = add("comment", "WFCommentActionText" => text)
    def text(*parts, name: "Text") = output("gettext", name, "WFTextActionText" => string(parts))

    # A Text action the person fills in while importing.
    def asked_text(name, question:, placeholder:, default: "")
      @questions << { "ActionIndex" => @actions.size, "Category" => "Parameter", "ParameterKey" => "WFTextActionText",
                      "Text" => question, "DefaultValue" => default }
      text(placeholder, name: name)
    end

    def set(name, ref) = add("setvariable", "WFVariableName" => name, "WFInput" => attachment(ref))

    def dictate = output("dictatetext", "Dictated Text", {})
    def ask_for(prompt) = output("ask", "Ask for Input", "WFAskActionPrompt" => prompt, "WFInputType" => "Text")
    def speak(ref) = add("speaktext", "WFText" => string([ref]))
    def show(ref) = add("showresult", "Text" => string([ref]))
    def stop = add("exit", {})

    def format_date(ref, format)
      output("format.date", "Formatted Date", "WFDate" => string([ref]), "WFDateFormatStyle" => "Custom", "WFDateFormat" => format)
    end

    # No replacement text: what the expression finds is taken out.
    def remove(ref, regexp, name: "Updated Text")
      output("text.replace", name, "WFInput" => string([ref]), "WFReplaceTextFind" => regexp, "WFReplaceTextRegularExpression" => true)
    end

    def split(ref, separator)
      output("text.split", "Split Text", "text" => attachment(ref), "WFTextSeparator" => "Custom",
                                         "WFTextCustomSeparator" => separator)
    end

    def last_item(ref) = output("getitemfromlist", "Item from List", "WFInput" => attachment(ref), "WFItemSpecifier" => "Last Item")
    def choose(ref) = output("choosefromlist", "Selected Item", "WFInput" => attachment(ref))

    def get(url, headers:) = output("downloadurl", "Contents of URL", "WFURL" => string(url), "WFHTTPMethod" => "GET", **headers(headers))

    def post(url, headers:, json:)
      output("downloadurl", "Contents of URL", "WFURL" => string(url), "WFHTTPMethod" => "POST", **headers(headers),
                                               "WFHTTPBodyType" => "JSON", "WFJSONValues" => dictionary(json))
    end

    # menu("A" => -> { … }, "B" => -> { … })
    def menu(cases)
      group("choosefrommenu", "WFMenuItems" => cases.keys) do |middle|
        cases.each do |title, body|
          middle.call("WFMenuItemTitle" => title)
          body.call
        end
      end
    end

    def each(ref, &) = group("repeat.each", "WFInput" => attachment(ref), &)
    def times(count, &) = group("repeat.count", "WFRepeatCount" => count, &)

    def if_any_value(ref, otherwise: nil, &) = branch(condition(ref, HAS_ANY_VALUE), otherwise, &)

    def if_is(ref, *texts, otherwise: nil, &)
      rows = texts.map { condition(ref, IS).merge("WFConditionalActionString" => _1) }
      return branch(rows.first, otherwise, &) if rows.size == 1

      any = { "WFActionParameterFilterPrefix" => 0, "WFActionParameterFilterTemplates" => rows, "WFContentPredicateBoundedDate" => false }
      branch({ "WFConditions" => { "Value" => any, "WFSerializationType" => "WFContentPredicateTableTemplate" } }, otherwise, &)
    end

    # Head fields as Shortcuts on macOS 27 writes them; 900 is the oldest Shortcuts that may open the file.
    def to_h
      { "WFWorkflowActions" => @actions, "WFWorkflowImportQuestions" => @questions, "WFWorkflowClientVersion" => "5022.0.12",
        "WFWorkflowMinimumClientVersion" => 900, "WFWorkflowMinimumClientVersionString" => "900",
        "WFWorkflowIcon" => { "WFWorkflowIconStartColor" => 463_140_863, "WFWorkflowIconGlyphNumber" => 61_440 },
        "WFWorkflowInputContentItemClasses" => INPUTS, "WFWorkflowOutputContentItemClasses" => [],
        "WFWorkflowTypes" => ["WFWorkflowTypeShowInSearch"],
        "WFQuickActionSurfaces" => [], "WFWorkflowHasOutputFallback" => false, "WFWorkflowHasShortcutInputVariables" => false }
    end

    private

    def add(id, params)
      @actions << { "WFWorkflowActionIdentifier" => "is.workflow.actions.#{id}", "WFWorkflowActionParameters" => params }
      nil
    end

    def output(id, name, params)
      uuid = next_uuid
      custom = OWN_NAMES.key?(id) && OWN_NAMES[id] != name ? { "CustomOutputName" => name } : {}
      add(id, { "UUID" => uuid, **custom, **params })
      Ref.new({ "Type" => "ActionOutput", "OutputUUID" => uuid, "OutputName" => name })
    end

    def with(ref, *steps)
      steps = steps.map { |kind, field, value| { "Type" => "WF#{kind}VariableAggrandizement", field => value } }
      Ref.new(ref.attachment.merge("Aggrandizements" => steps))
    end

    def group(id, start)
      group = { "GroupingIdentifier" => next_uuid }
      add(id, { **group, "WFControlFlowMode" => 0, **start })
      yield ->(params = {}) { add(id, { **group, "WFControlFlowMode" => 1, **params }) }
      uuid = next_uuid
      add(id, { **group, "WFControlFlowMode" => 2, "UUID" => uuid })
      Ref.new({ "Type" => "ActionOutput", "OutputUUID" => uuid, "OutputName" => "Repeat Results" })
    end

    def branch(condition, otherwise)
      group("conditional", condition) do |middle|
        yield
        next unless otherwise

        middle.call
        otherwise.call
      end
      nil
    end

    def condition(ref, code) = { "WFCondition" => code, "WFInput" => { "Type" => "Variable", "Variable" => attachment(ref) } }
    def attachment(ref) = { "Value" => ref.attachment, "WFSerializationType" => "WFTextTokenAttachment" }

    # Parts: strings and references, joined into one text.
    def string(parts)
      return parts.first if parts.all?(String) && parts.size == 1

      text = +""
      at = {}
      parts.each do |part|
        at["{#{text.length}, 1}"] = part.attachment if part.is_a?(Ref)
        text << (part.is_a?(Ref) ? MARK : part)
      end
      { "Value" => { "string" => text, "attachmentsByRange" => at }, "WFSerializationType" => "WFTextTokenString" }
    end

    def token_string(parts)
      made = string(parts)
      made.is_a?(String) ? { "Value" => { "string" => made }, "WFSerializationType" => "WFTextTokenString" } : made
    end

    def dictionary(hash)
      items = hash.map { |k, v| { "WFItemType" => 0, "WFKey" => token_string([k]), "WFValue" => token_string(Array(v)) } }
      { "Value" => { "WFDictionaryFieldValueItems" => items }, "WFSerializationType" => "WFDictionaryFieldValue" }
    end

    def headers(hash) = { "ShowHeaders" => true, "WFHTTPHeaders" => dictionary(hash) }

    # The same input gives the same file: ids come from the name and a counter.
    def next_uuid
      hex = Digest::SHA256.hexdigest("#{@name}/#{@uuids += 1}").upcase
      "#{hex[0, 8]}-#{hex[8, 4]}-4#{hex[13, 3]}-A#{hex[17, 3]}-#{hex[20, 12]}"
    end
  end
end
