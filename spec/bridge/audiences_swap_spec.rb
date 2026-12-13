# frozen_string_literal: true

require "spec_helper"
require "support/toy_audience"
require "samagotchi/session_observer"

RSpec.describe Samagotchi::Bridge::Audiences do
  let(:audiences) { described_class.new(poll_interval: 0.05) }
  let(:old_registration) { ToyAudience.registration }
  let(:new_registration) { ToyAudience.registration }

  before do
    audiences.bind(event_log: Samagotchi::SessionObserver.new, messages: -> { [] }, stopped: -> { false })
    audiences.register(old_registration)
  end

  after { audiences.stop_all }

  it "replaces a registration and detaches its open instances without joining" do
    instance = audiences.ask("toy", "v1")
    allow(instance).to receive(:detach).and_call_original
    expect(audiences.swap(["toy"], [new_registration])).to eq(1)
    expect(audiences.fetch("toy")).to equal(new_registration)
    expect(instance).to have_received(:detach).with(join: false)
    expect(instance).to be_closed
    join!(instance.instance_variable_get(:@thread), "detached audience")
  end

  it "attaches the next ask on the new projector" do
    made = []
    first = audiences.ask("toy", "v1")
    replacement = ToyAudience.registration(projector: -> { made << :new; ToyAudience::Projector.new })
    audiences.swap(["toy"], [replacement])
    second = audiences.ask("toy", "v1")
    expect(second).not_to equal(first)
    expect(made).to eq([:new])
    join!(first.instance_variable_get(:@thread), "old audience")
  end

  it "does not attach or start a thread when there is no open instance" do
    before = Thread.list
    allow(new_registration.projector).to receive(:call).and_call_original
    expect(audiences.swap(["toy"], [new_registration])).to eq(0)
    expect(audiences.instance("toy", "v1")).to be_nil
    expect(new_registration.projector).not_to have_received(:call)
    expect(Thread.list - before).to be_empty
  end

  it "removes a dropped name and detaches its instances" do
    instance = audiences.ask("toy", "v1")
    expect(audiences.swap(["toy"], [])).to eq(1)
    expect(audiences.fetch("toy")).to be_nil
    expect(instance).to be_closed
    join!(instance.instance_variable_get(:@thread), "dropped audience")
  end

  it "leaves another audience's instances attached" do
    audiences.register(ToyAudience.registration(name: "other"))
    other = audiences.ask("other", "v1")
    audiences.swap(["toy"], [new_registration])
    expect(audiences.instance("other", "v1")).to equal(other)
    expect(other).not_to be_closed
  end

  it "returns while an instance's projector is blocked" do
    entered = Queue.new
    release = Queue.new
    registration = ToyAudience.registration(projector: -> { ToyAudience::Projector.new(on_event: ->(_) { entered << true; release.pop }) })
    audiences.swap(["toy"], [registration])
    instance = audiences.ask("toy", "v1")
    audiences.instance_variable_get(:@event_log).notify(type: :turn_started, turn_id: "t1")
    pop!(entered, "projector entered")
    expect(audiences.swap(["toy"], [new_registration])).to eq(1)
    expect(instance.instance_variable_get(:@thread)).to be_alive
  ensure
    release << true if release
    join!(instance.instance_variable_get(:@thread), "blocked audience") if instance
  end

  it "discards an attach overtaken by a swap and attaches the next ask on the new registration" do
    entered = Queue.new
    release = Queue.new
    registration = ToyAudience.registration(projector: -> { entered << true; release.pop; ToyAudience::Projector.new })
    audiences.swap(["toy"], [registration])
    thread = Thread.new { audiences.attach("toy", "v1") }
    pop!(entered, "projector factory entered")
    expect(audiences.swap(["toy"], [new_registration])).to eq(0)
    release << true
    expect(join!(thread, "overtaken attach").value).to be_nil
    expect(audiences.ask("toy", "v1").instance_variable_get(:@registration)).to equal(new_registration)
  ensure
    release << true if release
    join!(thread, "attach") if thread
  end

  it "does not strike a viewer when an instance on the old registration strikes out after a swap" do
    instance = audiences.ask("toy", "v1")
    expect(audiences.swap(["toy"], [new_registration])).to eq(1)
    audiences.send(:detached, %w[toy v1], instance, true, old_registration)
    expect(audiences.ask("toy", "v1")).not_to be_nil
  end

  it "clears a viewer's strike on swap" do
    audiences.send(:detached, %w[toy v1], nil, true, old_registration)
    expect(audiences.ask("toy", "v1")).to be_nil
    audiences.swap(["toy"], [new_registration])
    expect(audiences.ask("toy", "v1")).not_to be_nil
  end
end
