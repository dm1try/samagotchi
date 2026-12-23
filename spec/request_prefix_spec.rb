# frozen_string_literal: true

require "samagotchi/request_prefix"

# Where a request first differs from the last one, for ReprefillMeter.
RSpec.describe Samagotchi::RequestPrefix do
  def tool(name, **more) = { type: "function", function: { name: name, description: "does #{name}" }, **more }

  def chat(*messages, system: "SYSTEM", tools: [tool("read")], thinking: { reasoning_effort: "high" })
    described_class.chat(messages: [{ role: "system", content: system, cache_split: 3 }, *messages], tools: tools, thinking: thinking)
  end

  def user(text) = { role: "user", content: [{ type: "text", text: text }] }
  def reply(text, **more) = { role: "assistant", content: text, **more }
  def change(before, after) = after.change_from(before)

  describe ".chat" do
    it "sees no change in the same request or in one that only adds" do
      before = chat(user("hi"))
      expect(change(before, chat(user("hi")))).to be_nil
      expect(change(before, chat(user("hi"), reply("yes"), user("more")))).to be_nil
    end

    it "doesn't count the system message's cache_split (a reset empties it mid-turn)" do
      with = described_class.chat(messages: [{ role: "system", content: "S", cache_split: 1 }], tools: [], thinking: {})
      without = described_class.chat(messages: [{ role: "system", content: "S" }], tools: [], thinking: {})
      expect(change(with, without)).to be_nil
    end

    it "names the first thing that differs: tools, system, thinking, history" do
      before = chat(user("hi"))
      other = { system: "OTHER", thinking: {} }
      expect(change(before, chat(user("x"), tools: [tool("grep")], **other)).at).to eq(:tools)
      expect(change(before, chat(user("x"), **other)).at).to eq(:system)
      expect(change(before, chat(user("x"), thinking: {})).at).to eq(:thinking)
      expect(change(before, chat(user("x"))).at).to eq(:history)
    end

    it "counts the bytes still the same: none after the tools, the equal start of the system text, the equal messages" do
      before = chat(user("a" * 100), user("b" * 50))
      expect(change(before, chat(tools: [])).kept).to eq(0)
      expect(change(before, chat(user("a" * 100), user("c"))).kept).to eq(before.bytes - 58) # with its "user" and "text"
      expect(change(before, chat(thinking: {})).kept).to be_nil

      long = chat(system: "#{"é" * 5_000}tail one")
      moved = change(long, chat(system: "#{"é" * 5_000}tail two"))
      expect(moved.kept).to eq(long.bytes - "one".bytesize)
    end

    it "takes a history cut short (a rollback) as a change there" do
      cut = change(chat(user("a"), reply("b"), user("c")), chat(user("a")))
      expect(cut.at).to eq(:history)
      expect(cut.kept).to eq(chat(user("a")).bytes)
    end

    it "says when the first changed message lost its thinking, as a field or as Messages blocks" do
      thought = reply("a", reasoning_content: "hmm")
      blocks = reply("a", anthropic_content: [{ "type" => "thinking", "thinking" => "hmm" }, { "type" => "text", "text" => "a" }])
      expect(change(chat(thought), chat(reply("a"))).dropped).to eq(:old_thinking)
      expect(change(chat(blocks), chat(reply("a"))).dropped).to eq(:old_thinking)
      expect(change(chat(thought), chat(reply("b", reasoning_content: "hmm"))).dropped).to be_nil
      expect(change(chat(reply("a")), chat(reply("b"))).dropped).to be_nil
    end

    it "says when the first changed message lost its image (the image window moved on)" do
      picture = { role: "user", content: [{ type: "text", text: "look" }, { type: "image_url", image_url: { url: "data:x" } }] }
      expect(change(chat(picture), chat(user("look\n[image a.png not sent]"))).dropped).to eq(:old_images)
      expect(change(chat(user("look")), chat(picture)).dropped).to be_nil
    end

    it "takes the deferred tools as some or none, not by name" do
      one = chat(tools: [tool("read"), tool("a", defer_loading: true)])
      two = chat(tools: [tool("read"), tool("b", defer_loading: true), tool("a", defer_loading: true)])
      expect(change(one, two)).to be_nil
      expect(change(chat, one).at).to eq(:tools)
    end

    it "keeps no image data and no message, and counts an image as 4,000 bytes" do
      data = "data:image/png;base64,#{"QUJD" * 5_000}"
      image = { role: "user", content: [{ type: "image_url", image_url: { url: data } }] }
      prefix = chat(image)
      expect(Marshal.dump(prefix.to_h)).not_to include("QUJD")
      expect(prefix.bytes - chat.bytes).to be_between(4_000, 4_050)
      other = { role: "user", content: [{ type: "image_url", image_url: { url: "#{data}QUJD" } }] }
      expect(change(prefix, chat(other)).at).to eq(:history)
    end
  end

  describe ".native" do
    def native(system, rest) = described_class.native(prompt: "<s>#{system}</s>#{rest}", head: system)

    it "sees no change in a prompt that goes on from the last one" do
      expect(change(native("SYS", "hi"), native("SYS", "hi, more"))).to be_nil
    end

    it "tells a change in the system prompt from one after it, to the byte" do
      system = "s" * 10_000
      before = native(system, "é" * 6_000)
      late = change(before, native(system, "#{"é" * 5_000}x"))
      expect([late.at, late.kept]).to eq([:history, before.bytes - 2_000])
      early = change(before, native("#{"s" * 9_990}#{"t" * 10}", "é" * 6_000))
      expect([early.at, early.kept]).to eq([:system, 3 + 9_990])
      # Just after the head is history, though in the same 4 KB piece.
      expect(change(before, native(system, "x")).at).to eq(:history)
    end
  end

  it "takes the other loop's request as another model" do
    crossed = change(described_class.native(prompt: "p", head: "p"), chat)
    expect([crossed.at, crossed.kept]).to eq([:model, 0])
  end
end
