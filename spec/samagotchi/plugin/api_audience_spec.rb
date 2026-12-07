# frozen_string_literal: true

require "spec_helper"
require "samagotchi/plugin/api"
require "samagotchi/plugin/loader"
require "samagotchi/bridge/audience_contract"
require "samagotchi/audience_roles"

# chi.audience (docs/plugins.md, Audiences): a bundle gives how an
# audience's copy looks (projector, fold, seed); core decides who reads it
# (the role, from the name), its input filter and every who-field.
RSpec.describe "chi.audience" do
  let(:declared) { Samagotchi::Bridge::AudienceContract::Declared.new }
  let(:registries) { Samagotchi::Plugin::Registries.new(audiences: declared) }
  let(:contract) { Samagotchi::Bridge::AudienceContract }
  let(:fields) do
    { contract: contract::VERSION, interest: %w[generation_chunk], outputs: %w[generation_chunk],
      projector: ->(_viewer) { Object.new }, fold: -> { Object.new } }
  end

  def api(bundle = "participants")
    Samagotchi::Plugin::Api.new(bundle: bundle, label: "plugin.rb (bundle #{bundle})", registries: registries)
  end

  it "declares the audience when register returns, with core's role for its name, only once it returns" do
    chi = api
    chi.audience("participant", **fields)
    expect(declared.names).to eq([])

    chi.commit!
    declaration = declared.fetch("participant")
    expect(declaration).to have_attributes(bundle: "participants", role: :participant, contract: 1,
                                           interest: %w[generation_chunk], outputs: %w[generation_chunk], seed: nil)
    expect(chi.counts[:audiences]).to eq(1)
    # Later (a chi.init block): the worker registers audiences once, at its start.
    expect { chi.audience("participant", **fields) }
      .to raise_error(ArgumentError, "audience participant (bundle participants): declare it in register, not later")
  end

  it "refuses a name no role reads: a bundle can't claim a role (core maps roles to audiences)" do
    expect { api("mine").audience("watchers", **fields) }
      .to raise_error(ArgumentError, /\Aaudience watchers \(bundle mine\): no role reads it/)
  end

  it "refuses a role core has no input filter for: its projector would get the owner's raw events" do
    stub_const("Samagotchi::Web::AudienceRef::BY_ROLE", { "participant" => "participant", "auditor" => "audit" })
    expect { api("mine").audience("audit", **fields) }
      .to raise_error(ArgumentError, "audience audit (bundle mine): role auditor has no core input filter")
  end

  it "refuses another contract, with what this chi speaks" do
    expect { api("mine").audience("participant", **fields, contract: 2) }
      .to raise_error(ArgumentError, "audience participant (bundle mine): contract 2, this chi speaks 1: upgrade the bundle or chi")
  end

  it "refuses outputs or interest outside the contract" do
    expect { api.audience("participant", **fields, outputs: %w[generation_chunk snapshot]) }
      .to raise_error(ArgumentError, /outputs \["snapshot"\] are not in the contract/)
    expect { api.audience("participant", **fields, outputs: %w[usage_updated]) }
      .to raise_error(ArgumentError, /outputs \["usage_updated"\] are not in the contract/)
    expect { api.audience("participant", **fields, interest: %w[command_ran]) }
      .to raise_error(ArgumentError, /interest \["command_ran"\] is not in the contract/)
    expect { api.audience("participant", **fields, interest: :all) }.to raise_error(ArgumentError, /interest is a list/)
  end

  it "takes no who-field or filter from a bundle: those are core's" do
    %i[filter secrets persist viewers active viewer_valid holds_worker cwd role per_viewer].each do |key|
      expect { api.audience("participant", **fields, key => -> {}) }.to raise_error(ArgumentError, /unknown keyword: :#{key}/), key.to_s
    end
  end

  it "refuses factories that aren't callable, one declared twice or by another bundle, and a chi without plugins" do
    expect { api.audience("participant", **fields, projector: Object.new) }.to raise_error(ArgumentError, /projector is/)
    expect { api.audience("participant", **fields, seed: 1) }.to raise_error(ArgumentError, /seed is nil or/)
    twice = api
    twice.audience("participant", **fields)
    expect { twice.audience("participant", **fields) }.to raise_error(ArgumentError, "audience participant is declared twice")

    other = api("other")
    other.audience("participant", **fields)
    other.commit!
    expect { api("mine").audience("participant", **fields) }
      .to raise_error(ArgumentError, "audience participant (bundle mine) is already declared (other)")
    expect { api("other").tap { |again| again.audience("participant", **fields) }.commit! }.not_to raise_error

    bare = Samagotchi::Plugin::Registries.new
    expect { Samagotchi::Plugin::Api.new(bundle: "b", label: "l", registries: bare).audience("participant", **fields) }
      .to raise_error(ArgumentError, "this chi has no audiences (plugins: false)")
  end
end
