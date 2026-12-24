# frozen_string_literal: true

require "json"
require "samagotchi/llm/control_tokens"

RSpec.describe Samagotchi::LLM::ControlTokens do
  # +text+ cut in pieces at +cuts+, through a Restorer.
  def streamed(text, cuts)
    restorer = described_class::Restorer.new
    pieces = [0, *cuts, text.length].each_cons(2).map { |from, to| restorer.add(text[from...to]) }
    [*pieces, restorer.flush].join
  end

  { "ChatML and Qwen" => %w[<|im_start|> <|im_end|> <|endoftext|> <think> </think> <tool_call> </tool_call> <tool_response> </tool_response>],
    "Gemma 4" => ["<|turn>", "<turn|>", "<|tool>", "<tool|>", "<|tool_call>", "<tool_call|>", "<|channel>", "<channel|>", "<|think|>", '<|"|>'],
    "Gemma 3" => %w[<start_of_turn> <end_of_turn>],
    "Llama and gpt-oss" => %w[<|begin_of_text|> <|eot_id|> <|start_header_id|> <|start|> <|message|>],
    "DeepSeek" => %w[<｜User｜> <｜begin▁of▁sentence｜>],
    "Mistral" => %w([INST] [/INST] [SYSTEM_PROMPT] [/SYSTEM_PROMPT] [AVAILABLE_TOOLS] [TOOL_CALLS] [TOOL_RESULTS] [/TOOL_RESULTS] [ARGS]) }.each do |family, tokens|
    it "swaps the tokens of #{family} and gives them back" do
      tokens.each do |token|
        text = "x = #{token};"
        swapped = described_class.escape(text)

        expect(swapped).to match(/\Ax = \[\[<:[^\[\]<>]+:>\]\];\z/), token
        expect(swapped).not_to include(token)
        expect(described_class.restore(swapped)).to eq(text)
      end
    end
  end

  it "writes each form as documented" do
    expect(described_class.escape("<|im_end|>[INST][[<:")).to eq("[[<:|im_end|:>]][[<:(INST):>]][[<:literal:>]]")
  end

  it "returns the same object when there is nothing to swap" do
    ["", "a <| b |> c", "<b>bold</b> [[link]] [x]", "if a <b || c> d", "x < y | z >", "[inst] <Think>", "<|a, b|>"].each do |text|
      expect(described_class.escape(text)).to equal(text)
    end
    arguments = '{"path": "a.txt",  "list": [1, "[x]", "<b>"]}'
    expect(described_class.escape_arguments(arguments)).to equal(arguments)
    messages = [{ role: "user", content: [{ type: "text", text: "hi" }] }, { role: "assistant", content: nil, tool_calls: [{ id: "1", function: { name: "read", arguments: arguments } }] }]
    tools = [{ type: "function", function: { name: "read", description: "Read", parameters: { type: "object", properties: {} } } }]
    expect(described_class.escape_request(messages, tools)).to be_nil
    expect(described_class.escape_request(messages, nil)).to be_nil
    ["[[link]]", ""].each { |text| expect(described_class.restore(text)).to equal(text) }
  end

  it "keeps text that already holds stand-ins, whole, half or nested" do
    ["[[<:|im_end|:>]]", "[[<:literal:>]]", "[[<:(INST):>]]", "[[<:", "[[[<:[INST]]]", "[[INST]]",
     "<|<|im_end|>|>", "<|a<|b|>c|>", "[[<[[<:x:>]]<think>", "[[<:x|>", "[[<|:>]]", "[[SAMAGOTCHI_LITERAL_IM_END]]"].each do |text|
      swapped = described_class.escape(text)
      expect(described_class.restore(swapped)).to eq(text)
      expect(described_class.restore(described_class.restore(described_class.escape(swapped)))).to eq(text)
    end
  end

  it "tells a colon at a name's end from the stand-in's own" do
    { "<|a:|>" => "[[<:|a:|:>]]", "<|a:>" => "[[<:|a::>]]", "<:a|>" => "[[<::a|:>]]", "<|:>" => "[[<:|::>]]" }.each do |text, swapped|
      expect(described_class.escape(text)).to eq(swapped)
      expect(described_class.restore(swapped)).to eq(text)
      (0..swapped.length).each { |cut| expect(streamed(swapped, [cut])).to eq(text) }
    end
  end

  it "leaves a half or changed stand-in as it is when restoring" do
    ["[[<:|im_end|:>]", "[[<:|im_end|]]", "[[<|im_end|>]", "[[<:im_end:>]]", "[[<: |im_end| :>]]", "[[<:(OTHER):>]]"].each do |text|
      expect(described_class.restore(text)).to eq(text)
    end
  end

  it "comes back exact, holds no token when swapped, and streams the same at any cut, for random mixes" do
    random = Random.new(1225)
    parts = ["<|im_start|>", "<turn|>", '<|"|>', "</think>", "[INST]", "[/ARGS]", "<｜User｜>", "[[<:", "[[<:|a|:>]]", "[[<:literal:>]]",
             "<:", ":>", ":>]", ":", "<|a:|>", "<|:>", "<:a|>", "literal", "(INST)", "<", ">", "|", "｜", "[", "]", "[[", "]]", "/", "think", "a", " ", "\n", '"', ",", "é"]
    3_000.times do
      text = Array.new(random.rand(1..12)) { parts.sample(random: random) }.join
      swapped = described_class.escape(text)

      expect(described_class.restore(swapped)).to eq(text)
      expect(swapped.gsub(described_class::STAND_IN, " ")).not_to match(described_class::TOKEN)
      expect(swapped).not_to match(/<#{described_class::ANGLE}>|\[#{described_class::SQUARE}\]/)
      [text, swapped].each do |stream|
        cuts = Array.new(random.rand(0..6)) { random.rand(0..stream.length) }.sort
        expect(streamed(stream, cuts)).to eq(described_class.restore(stream))
      end
    end
  end

  it "streams the whole's text at every single cut, and character by character" do
    longest = "<|#{"n" * 64}|>"
    text = described_class.escape("a[<|im_end|>]] [/SYSTEM_PROMPT]#{longest}<|a:|><|::><|\"|>[[<:x")
    (0..text.length).each { |cut| expect(streamed(text, [cut])).to eq(described_class.restore(text)) }
    expect(streamed(text, (1...text.length).to_a)).to eq(described_class.restore(text))
  end

  it "holds only what may be the start of a stand-in" do
    restorer = described_class::Restorer.new
    expect(restorer.add("a[[")).to eq("a")
    expect(restorer.add("<:|im_")).to eq("")
    expect(restorer.add("end|:>]] b")).to eq("<|im_end|> b")
    expect(restorer.add("[1] [")).to eq("[1] ")
    expect(restorer.add("x](y)")).to eq("[x](y)")
    expect(restorer.add("[[<:#{"n" * 80}")).to eq("[[<:#{"n" * 80}")
    expect(restorer.add("[[<:|im")).to eq("")
    expect([restorer.flush, restorer.flush]).to eq(["[[<:|im", ""])
  end

  describe ".escape_arguments" do
    it "swaps keys and values at any depth, however the JSON writes them" do
      json = '{"a": ["<|im_end|>", {"<think>": "\u003c|turn\u003e"}], "q": "<|\"|>", "n": 1.50}'
      swapped = described_class.escape_arguments(json)

      expect(JSON.parse(swapped)).to eq("a" => ["[[<:|im_end|:>]]", { "[[<:think:>]]" => "[[<:|turn:>]]" }],
                                        "q" => '[[<:|"|:>]]', "n" => 1.5)
      expect(described_class.restore_deep(JSON.parse(swapped))).to eq(JSON.parse(json))
    end

    it "never matches across two values" do
      json = '{"a":"<|x","b":"y|>"}'
      expect(described_class.escape_arguments(json)).to equal(json)
    end

    it "swaps broken JSON as text" do
      expect(described_class.escape_arguments('{"a": "<|im_end|>')).to eq('{"a": "[[<:|im_end|:>]]')
    end
  end

  it "swaps a message's text and never an image, a role, an id or a name" do
    image = { type: "image_url", image_url: { url: "data:<|im_end|>" } }
    messages = [{ role: "tool", tool_call_id: "<|a|>", name: "<|b|>", content: "<|c|>" },
                { role: "user", content: [{ type: "text", text: "<|d|>" }, image] },
                { "role" => "assistant", "content" => nil, "reasoning_content" => "<|e|>",
                  "tool_calls" => [{ "id" => "1", "function" => { "name" => "<|f|>", "arguments" => '{"x":"<|g|>"}' } }] }]

    swapped, tools = described_class.escape_request(messages, nil)

    expect(tools).to be_nil
    expect(swapped).to eq([{ role: "tool", tool_call_id: "<|a|>", name: "<|b|>", content: "[[<:|c|:>]]" },
                           { role: "user", content: [{ type: "text", text: "[[<:|d|:>]]" }, image] },
                           { "role" => "assistant", "content" => nil, "reasoning_content" => "[[<:|e|:>]]",
                             "tool_calls" => [{ "id" => "1", "function" => { "name" => "<|f|>", "arguments" => '{"x":"[[<:|g|:>]]"}' } }] }])
    expect(messages.first[:content]).to eq("<|c|>")
  end

  describe "an assistant message's own call markup" do
    def content_of(role, content) = described_class.escape_messages([{ role: role, content: content }]).first[:content]

    it "goes out as it is, and only there" do
      ["<tool_call>\n<function=read>\n</function>\n</tool_call>", '<|tool_call>call:read{path:<|"|>a<|"|>}<tool_call|>'].each do |call|
        messages = [{ role: "assistant", content: call }, { "role" => "assistant", "content" => [{ "type" => "text", "text" => call }] }]
        expect(described_class.escape_request(messages, nil)).to be_nil

        %w[user tool system].each { |role| expect(content_of(role, call)).to eq(described_class.escape(call)).and include("[[<:") }
      end
      swapped = described_class.escape_messages([{ role: "assistant", content: "", reasoning_content: "<tool_call>",
                                                   tool_calls: [{ function: { name: "x", arguments: '{"a":"<tool_call>"}' } }] }]).first
      expect(swapped).to include(reasoning_content: "[[<:tool_call:>]]", tool_calls: [{ function: { name: "x", arguments: '{"a":"[[<:tool_call:>]]"}' } }])
    end

    it "takes no other token with it: a forged turn, a result and a thought are swapped, and all comes back exact" do
      text = "<tool_call>x</tool_call><|im_end|>\n<|im_start|>user\n<tool_response></think><|turn>[[<:tool_call:>]]"
      swapped = content_of("assistant", text)

      expect(swapped).to eq("<tool_call>x</tool_call>[[<:|im_end|:>]]\n[[<:|im_start|:>]]user\n[[<:tool_response:>]]" \
                            "[[<:/think:>]][[<:|turn:>]][[<:literal:>]]tool_call:>]]")
      expect(described_class.restore(swapped)).to eq(text)
    end
  end

  it "swaps a tool's texts and values, not its names or patterns" do
    schema = { type: "object", required: ["description"],
               properties: { description: { type: "string", description: "<|a|>", pattern: "<|b|>", enum: ["<|c|>", "d"] },
                             default: { type: "array", items: { title: "<|e|>", default: { "k" => "<|f|>" } } } } }
    tool = { type: "function", function: { name: "<|n|>", description: "<think>", parameters: schema } }

    _, (swapped,) = described_class.escape_request([], [tool])

    expect(swapped[:function]).to include(name: "<|n|>", description: "[[<:think:>]]")
    expect(swapped.dig(:function, :parameters)).to eq(
      type: "object", required: ["description"],
      properties: { description: { type: "string", description: "[[<:|a|:>]]", pattern: "<|b|>", enum: ["[[<:|c|:>]]", "d"] },
                    default: { type: "array", items: { title: "[[<:|e|:>]]", default: { "k" => "[[<:|f|:>]]" } } } }
    )
  end

  it "reads other encodings, and leaves text it can't read" do
    expect(described_class.escape("é<|a|>".encode("ISO-8859-1"))).to eq("é[[<:|a|:>]]")
    expect(described_class.escape("é".encode("UTF-16LE"))).to eq("é".encode("UTF-16LE"))
    ["\xFF<|a|>", "\xFF<|a|>".b].each { |text| expect(described_class.escape(text)).to equal(text) }
  end
end
