# frozen_string_literal: true

require "samagotchi/answered_model"
require "samagotchi/served_ref"

RSpec.describe Samagotchi::AnsweredModel do
  def of(**names) = described_class.of(**names)

  it "names the model that answered, else the one asked" do
    expect(of(answered: "q8", asked: "q4", configured: "served").id).to eq("q8")
    expect(of(asked: "q4", configured: "served").id).to eq("q4")
    expect(of(answered: " ", asked: "q4").id).to eq("q4")
    expect(of(answered: "served", asked: "q4").id).to eq("q4")
  end

  it "never takes a moving word for a name, nor promotes the configured one" do
    ["served", "SERVED", " served ", "main:served", "main:Served", "", nil].each do |word|
      expect(of(answered: word, asked: word, configured: "fast").id).to be_nil
    end
    expect(of(configured: "q8").id).to be_nil
  end

  it "knows the words ServedRef knows" do
    ["served", "SERVED", "main:served", "q8", "main:q8", "a:b:served", "observed", "", nil].each do |text|
      expect(described_class.moving?(text)).to eq(Samagotchi::ServedRef.stored?(text)), text.inspect
    end
  end

  it "gives a record its fields: the id alone when nothing else says more" do
    expect(of(answered: "q8", asked: "q8", configured: "q8").to_fields).to eq(model: "q8")
    expect(of(answered: "q8", asked: "q4", configured: "served").to_fields)
      .to eq(model: "q8", model_asked: "q4", model_configured: "served")
    expect(of(asked: "q4").to_fields(:triage_model)).to eq(triage_model: "q4")
    expect(of(asked: "q4", configured: "fast").to_fields(:triage_model)).to eq(triage_model: "q4", triage_model_configured: "fast")
  end

  it "says unknown only without an id" do
    expect(of(asked: "served", configured: "served").to_fields).to eq(model: nil, model_configured: "served", model_unknown: true)
    expect(of.to_fields).to eq(model: nil, model_unknown: true)
    expect(of(answered: "q8").to_fields).not_to have_key(:model_unknown)
  end

  it "has words for people" do
    expect(of(asked: "q8", configured: "served").label).to eq("q8")
    expect(of(configured: "main:served").label).to eq("unknown (main:served)")
    expect(of.label).to eq("unknown")
  end

  it "reads what a System 1 backend told its observer" do
    expect(described_class.told({ model: "q4", served_model: "q8" }, configured: "served").to_fields)
      .to eq(model: "q8", model_asked: "q4", model_configured: "served")
    expect(described_class.told({}, configured: "jev").to_fields).to eq(model: "jev")
    expect(described_class.told({}, configured: "served").id).to be_nil
  end
end
