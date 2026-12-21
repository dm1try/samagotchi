# frozen_string_literal: true

require "json"
require "samagotchi/thinking_notices"
require "samagotchi/host_registry"

# The notices' own failures (spec/engine_thinking_notice_spec.rb has what
# they say): one that fails says nothing and the turn goes on, with a log
# line once per process.
RSpec.describe Samagotchi::ThinkingNotices do
  let(:registry) { Samagotchi::HostRegistry.new(hosts_config: { "box" => { host: "box.test", port: 8080 } }) }
  let(:target) { registry.resolve("box:qwen-small") }
  let(:profile) { Samagotchi::ModelProfile.named("qwen36") }
  let(:said) { [] }
  let(:lines) { [] }

  before do
    %i[warn debug].each do |level|
      allow(Samagotchi::Log).to receive(level).and_wrap_original do |original, tag, event, **fields|
        lines << [level, event, fields[:error]] if event == "thinking_notice_failed"
        original.call(tag, event, **fields)
      end
    end
  end

  def notices(notify) = described_class.new(session: -> {}, profile: -> { profile }, notify: notify)

  it "says an effort native Qwen can't do once, keeping the turn's level and model" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    2.times { subject.turn_started(:low, target) }

    expect(subject.turn).to eq([:low, target])
    expect(said).to eq([["low isn't supported by native qwen36 on box; thinking stays as the model has it", :info, "thinking"]])
  end

  it "says a Qwen whose template opens a thought thinks, with no effort control" do
    template = File.read(File.expand_path("fixtures/llama_cpp/props_qwen36_unsloth.json", __dir__))
    allow(target.client).to receive(:cached_server_props).with(model: "qwen-small")
                                                         .and_return(Samagotchi::Client::ServerProps.new(body: JSON.parse(template), status: :ok))
    notices(->(text, level, source) { said << [text, level, source] }).turn_started(:medium, target)

    expect(said).to eq([["medium isn't supported by native qwen36 on box; it thinks, with no effort control " \
                         "(minimal, low, medium, high, xhigh and max think the same)", :info, "thinking"]])
  end

  it "logs a notice that fails, warning once, and raises nothing" do
    subject = notices(->(*) { raise IOError, "sink gone" })

    subject.turn_started(:low, target)
    subject.thinking_refused(level: :off, model: "qwen-small", detail: "no")

    expect(lines).to eq([[:warn, "thinking_notice_failed", "IOError"], [:debug, "thinking_notice_failed", "IOError"]])
  end

  it "says mapped levels once per host, model and requested level" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    event = { host: "box", model: "model-a", level: :max, sent: :xhigh, why: :not_offered }
    allow(Samagotchi::Log).to receive(:info)
    2.times { subject.thinking_mapped(event) }
    subject.thinking_mapped(event.merge(model: "model-b"))
    subject.thinking_mapped(event.merge(level: :xhigh, sent: :high))
    expect(Samagotchi::Log).to have_received(:info).once.with(:model, "thinking_mapped",
                                                              level: :max, sent: :xhigh, host: "box", model: "model-a", why: :not_offered)
    expect(Samagotchi::Log).not_to have_received(:warn).with(:model, "thinking_mapped", anything)
    expect(said.map(&:first)).to eq(["max isn't offered by model-a on box; running at xhigh",
                                     "max isn't offered by model-b on box; running at xhigh",
                                     "xhigh isn't offered by model-a on box; running at high"])
  end

  it "distinguishes an unknown list from a failed read and mentions sampling only on OpenAI" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    event = { host: "box", model: "m", level: :max, sent: :high, why: :unknown, messages: false }
    subject.thinking_mapped(event)
    subject.thinking_mapped(event.merge(model: "claude", messages: true))
    subject.thinking_mapped(event.merge(model: "other", why: :failed))
    expect(said.map(&:first)).to eq(["box doesn't say which levels m takes; max runs at high " \
                                      "(sampling: {reasoning_effort: max} sends it as it is)",
                                     "box doesn't say which levels claude takes; max runs at high",
                                     "couldn't read box's model list; max runs at high"])
  end

  it "says a model always thinks when off runs at an effort its list doesn't name" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    event = { host: "box", model: "m", level: :off, sent: :low, why: :unlisted, messages: false }
    subject.thinking_mapped(event)
    subject.thinking_mapped(event.merge(model: "listed", why: :not_offered))
    expect(said.map(&:first)).to eq(["m always thinks on box; off runs at low", "off isn't offered by listed on box; running at low"])
  end

  it "keeps refusal notices and off-honoured suppression specific to model and level" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    subject.turn_started(:off, target)
    subject.thinking_refused(level: :off, model: "qwen-small", detail: "no")
    subject.thinking_refused(level: :low, model: "qwen-small", detail: "no")
    subject.thinking_refused(level: :off, model: "other", detail: "no")
    expect(said.length).to eq(3)
  end

  it "notices a refused sampling field after logging it" do
    subject = notices(->(text, level, source) { said << [text, level, source] })
    subject.turn_started(:low, target)
    said.clear
    allow(Samagotchi::Log).to receive(:info)

    subject.sampling_refused(model: "qwen-small", detail: "temperature unsupported")
    subject.sampling_refused(model: "qwen-small", detail: "temperature unsupported")

    expect(Samagotchi::Log).to have_received(:info).twice
    expect(said).to eq([["box refused sampling for qwen-small (temperature unsupported); sent without it from now on",
                         :warn, "sampling"]])
  end
end
