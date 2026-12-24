# frozen_string_literal: true

require "tmpdir"
require "samagotchi/client"
require "samagotchi/llm/llama_server"
require_relative "../support/cache_log"

RSpec.describe Samagotchi::LLM::LlamaServer do
  include CacheLog

  def answered(body) = Samagotchi::Client::ServerProps.new(body: body, status: :ok, code: 200)
  def failed(code) = Samagotchi::Client::ServerProps.new(body: nil, status: code ? :http_error : :network_error, code: code)

  def decide(props, model: "m", server: "http://box/v1", setting: :ask)
    described_class.control_tokens(server: server, model: model, setting: setting) { props }.deconstruct
  end

  it "says escape for a llama.cpp, keep for another server, and escape while it can't tell" do
    { answered({ "build_info" => "b1" }) => %i[escape llama_cpp], answered({ "chat_template" => "" }) => %i[escape llama_cpp],
      answered({ "model" => "x" }) => %i[keep other_server], answered(nil) => %i[keep other_server], failed(404) => %i[keep other_server],
      failed(401) => %i[escape no_answer], failed(503) => %i[escape no_answer], failed(nil) => %i[escape no_answer],
      nil => %i[escape no_answer] }.each_with_index do |(props, decision), index|
      expect(decide(props, server: "http://box#{index}/v1")).to eq(decision), props.inspect
    end
  end

  it "keeps the last clear answer per server and model until another clear one" do
    expect(decide(failed(404))).to eq(%i[keep other_server])
    [failed(nil), failed(503), failed(401), nil].each { |props| expect(decide(props)).to eq(%i[keep last_answer]) }
    expect(decide(failed(nil), model: "other")).to eq(%i[escape no_answer])
    expect(decide(failed(nil), server: "http://b/v1")).to eq(%i[escape no_answer])

    expect(decide(answered({ "build_info" => "b1" }))).to eq(%i[escape llama_cpp])
    expect(decide(failed(503))).to eq(%i[escape last_answer])
  end

  it "asks nothing when the setting says escape" do
    decision = described_class.control_tokens(server: "http://box/v1", model: "m", setting: :escape) { raise "asked" }
    expect(decision).to have_attributes(mode: :escape, reason: :setting, escape?: true)
  end

  it "logs a decision once per server and model, and again when it changes" do
    Dir.mktmpdir do |dir|
      log_to(File.join(dir, "chi.log"))
      2.times { decide(failed(404)) }
      decide(failed(404), model: "other")
      decide(answered({ "build_info" => "b1" }))

      lines = log_records.select { |record| record.event == "control_tokens" }.map { |record| record.fields.values.join(" ") }
      expect(lines).to eq(["keep other_server http://box/v1 m", "keep other_server http://box/v1 other", "escape llama_cpp http://box/v1 m"])
    end
  end
end
