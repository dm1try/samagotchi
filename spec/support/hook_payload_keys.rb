# frozen_string_literal: true

require "samagotchi/hooks"

# A fired hook event against its builder (Hooks::Payloads): the keys chi
# promises for +name+, no other one, and every key that is always there. The
# runtime keys Registry#fire adds are left out.
module HookPayloadKeys
  def expect_hook_payload(name, event)
    payloads = Samagotchi::Hooks::Payloads
    own = event.keys - [:type] - payloads::RUNTIME
    expect(event[:type]).to eq(name)
    expect(own - payloads.keys(name)).to eq([]), "#{name} was fired with #{(own - payloads.keys(name)).inspect}, not in Hooks::Payloads"
    expect(payloads.required(name) - own).to eq([]), "#{name} was fired without #{(payloads.required(name) - own).inspect}"
  end
end
