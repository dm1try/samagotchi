# frozen_string_literal: true

require "json"
require "tmpdir"
require "samagotchi/tool_runner"
require "samagotchi/tools/builtins"
require "samagotchi/vision_support"
require_relative "support/fake_chat_adapter"
require_relative "support/test_backend"

# Any tool's result can carry images (a String that responds to #images):
# ToolRunner stores each one with the session, or adds a line saying why
# not, and keeps the tool's text.
RSpec.describe "tool results with images" do
  let(:dir) { Dir.mktmpdir("chi-session") }
  let(:png_path) { File.expand_path("fixtures/images/tiny.png", __dir__) }
  let(:gif_path) { File.expand_path("fixtures/images/tiny.gif", __dir__) }
  let(:limits) { Samagotchi::ImageStore::Limits.new(max_side: 1568, max_bytes: 3_750_000, max_per_request: 20) }
  let(:vision) { Samagotchi::VisionContext.new(session_dir: dir, limits: limits, resizer: Samagotchi::ImageResizer.new(nil)) }
  let(:blind) { vision.with(capability: Samagotchi::VisionSupport::Answer.new(value: false, reason: "hosts.main sets vision: false")) }
  let(:with_images) do
    Class.new(String) do
      attr_reader :images

      def initialize(text, images)
        @images = images
        super(text)
      end
    end
  end

  after { FileUtils.rm_rf(dir) }

  def registry_with(images, text: "two shots")
    klass = with_images
    Samagotchi::Tools::Builtins.registry.tap do |r|
      r.register("shots", schema: { parameters: { properties: {} } }, source: "sample-plugin",
                          handler: ->(*) { klass.new(text, images) })
    end
  end

  def context_of(tool_host, vision)
    run_context(tools: tool_host.tools, settings: tool_host.turn_settings.with(vision: vision))
  end

  describe "ToolRunner" do
    let(:events) { [] }

    def run(images, vision: self.vision)
      tool_host = test_tool_host(tools: registry_with(images))
      Samagotchi::ToolRunner.new(tool_host).run({ name: "shots", args: {} }, context: context_of(tool_host, vision), iteration: 1, call_index: 1, call_count: 1,
                                                                         on_stream_event: ->(e) { events << e }, max_tool_output_chars: nil)
    end

    it "stores every image, from a path or raw bytes, and keeps the text" do
      result = run([{ path: png_path }, { bytes: File.binread(gif_path), name: "shot.gif" }])
      expect(result.output).to eq("[shots]\ntwo shots")
      expect(result.images.map { |ref| ref[:name] }).to eq(%w[tiny.png shot.gif])
      expect(result.images.map { |ref| ref[:source] }).to eq(%w[tool tool])
      expect(result.images).to all(satisfy { |ref| File.exist?(File.join(dir, ref[:file])) })
      expect(events.last[:images]).to eq(result.images)
    end

    it "keeps the text and the good images when one entry is bad" do
      result = run([{ path: png_path }, { bytes: "not an image", name: "junk.bin" }, { nope: 1 }, "x"])
      expect(result.images.size).to eq(1)
      expect(result.output).to eq("[shots]\ntwo shots\nError: junk.bin is not an image chi can send (png, jpeg, gif, webp)\n" \
                                    "Error: image 3 is not {path:} or {bytes:, name:}\nError: image 4 is not {path:} or {bytes:, name:}")
    end

    it "attaches at most 4 images and says which were left out" do
      result = run(Array.new(6) { |i| { bytes: File.binread(png_path), name: "shot#{i + 1}.png" } })
      expect(result.images.size).to eq(4)
      expect(result.output).to end_with("shot5.png is not attached: at most 4 images per tool result\n" \
                                          "shot6.png is not attached: at most 4 images per tool result")
    end

    it "tells a model that can't see images so, and keeps the text" do
      result = run([{ path: png_path }, { bytes: File.binread(gif_path), name: "shot.gif" }], vision: blind)
      expect(result.output).to eq("[shots]\ntwo shots\ntiny.png is an image; this model can't see images\n" \
                                    "shot.gif is an image; this model can't see images")
      expect(result.images).to be_nil
      expect(Dir.exist?(File.join(dir, "images"))).to be(false)
    end

    it "caps raw bytes like a file (nothing over 50 MB is read)" do
      stub_const("Samagotchi::ImageStore::MAX_SOURCE_BYTES", 10)
      result = run([{ bytes: File.binread(png_path), name: "big.png" }])
      expect(result.output).to end_with("Error: big.png is too large (over 50 MB)")
    end
  end

  describe "the chat loop" do
    let(:tool_host) { test_tool_host(tools: registry_with([{ path: png_path }, { path: gif_path }])) }
    let(:adapter) { FakeChatAdapter.new(FakeChatAdapter.tools(["c1", "shots", {}]), FakeChatAdapter.text("two")) }
    let(:backend) { test_chat_loop(tool_host, adapter: adapter) }

    def complete(messages) = backend.complete(messages: messages, model_name: "m", context: context_of(tool_host, vision))

    it "follows the tool message with one user message holding both pictures" do
      result = complete([{ role: "user", content: "shoot" }])

      wire = adapter.requests.last[:messages]
      expect(wire.map { |m| m[:role] }).to eq(%w[user assistant tool user])
      expect(wire[2][:content]).to eq("[shots]\ntwo shots")
      expect(wire[3][:content].map { |part| part[:type] }).to eq(%w[text image_url image_url])
      expect(result.conversation.find { |m| m[:role] == "tool_response" }[:images].size).to eq(2)
    end

    it "saves both images on the tool_response and sends them on the next request and a replay" do
      result = complete([{ role: "user", content: "take two shots" }])
      tool_response = result.conversation.find { |m| m[:role] == "tool_response" }
      expect(tool_response[:images].map { |ref| ref[:name] }).to eq(%w[tiny.png tiny.gif])
      sent = images_sent(adapter.requests.last)
      expect(sent.size).to eq(2)

      # A reload: the saved conversation (string keys) sends the same images.
      saved = JSON.parse(JSON.generate(result.conversation)).map { |m| m.transform_keys(&:to_sym) }
      complete(saved + [{ role: "user", content: "again?" }])
      expect(images_sent(adapter.requests.last)).to eq(sent)
    end

    def images_sent(request)
      request[:messages].flat_map { |m| Array(m[:content]).grep(Hash) }.select { |part| part[:type] == "image_url" }
    end
  end
end
