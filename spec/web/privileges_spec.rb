# frozen_string_literal: true

require "spec_helper"
require "samagotchi/web/privileges"

# The registry of named privileges (Web::Privileges): what each implies,
# the owner's set (every one) and a participant's.
RSpec.describe Samagotchi::Web::Privileges do
  it "names each privilege once, in lower snake case, and each implied one is registered" do
    names = described_class::REGISTRY.map(&:name)
    expect(names).to eq(names.uniq)
    expect(names).to all(match(/\A[a-z]+(_[a-z]+)*\z/))
    expect(described_class::REGISTRY.flat_map(&:implies)).to all(satisfy { |name| names.include?(name) })
  end

  it "implies only the explicit any-to-own pairs; send has no owner twin" do
    implies = described_class::REGISTRY.reject { |p| p.implies.empty? }.to_h { |p| [p.name, p.implies] }
    expect(implies).to eq("stop_any_turn" => %w[stop_own_turn], "steer_any_turn" => %w[steer_own_turn],
                          "revise" => %w[revise_own_turn], "prompt_history" => %w[own_prompt_history])
    expect(described_class.fetch("send").implies).to be_empty
  end

  it "closes a set over implies, keeping its order and appending each implied name once" do
    expect(described_class.closure(%w[revise send])).to eq(%w[revise send revise_own_turn])
    expect(described_class.closure(%i[stop_any_turn stop_own_turn])).to eq(%w[stop_any_turn stop_own_turn])
    expect(described_class.closure([])).to eq([])
    expect(described_class.closure(%w[send])).to be_frozen
  end

  it "refuses a name it doesn't register" do
    expect { described_class.fetch("admin") }.to raise_error(described_class::Unknown, /admin/)
    expect { described_class.closure(%w[send admin]) }.to raise_error(described_class::Unknown)
    expect { described_class.page_names(%w[nope]) }.to raise_error(described_class::Unknown)
  end

  it "gives the owner every registered privilege, in the registry's order, closed over implies" do
    expect(described_class::OWNER).to eq(described_class::REGISTRY.map(&:name))
    expect(described_class.closure(described_class::OWNER)).to eq(described_class::OWNER)
    expect(described_class::OWNER).to be_frozen
  end

  it "gives a participant their own names, working_set, images and the participant routes, never an owner-only one" do
    expect(described_class::PARTICIPANT).to eq(%w[send stop_own_turn steer_own_turn revise_own_turn own_prompt_history
                                                  working_set images participant])
    expect(described_class.closure(described_class::PARTICIPANT)).to eq(described_class::PARTICIPANT)
    expect(described_class::PARTICIPANT).not_to include("owner", "revise", "stop_any_turn", "steer_any_turn", "prompt_history")
  end

  it "lists for a page every privilege but the routes' two" do
    expect(described_class.page_names(described_class::OWNER)).to eq(described_class::OWNER - %w[owner participant])
    expect(described_class.page_names(described_class::PARTICIPANT)).to eq(described_class::PARTICIPANT - %w[participant])
  end
end
