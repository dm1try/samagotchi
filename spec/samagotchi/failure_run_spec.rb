# frozen_string_literal: true

require "spec_helper"
require "samagotchi/failure_run"

RSpec.describe Samagotchi::FailureRun do
  subject(:failures) { described_class.new(area: :context, event: "poller_crashed") }

  it "writes the first failure through the supplied logger" do
    error = IOError.new("offline")
    record = ->(caught) { Samagotchi::Log.exception(:context, "poller_crashed", caught) }
    allow(Samagotchi::Log).to receive(:exception)

    failures.failed!(error, &record)

    expect(Samagotchi::Log).to have_received(:exception).with(:context, "poller_crashed", error).once
  end

  it "logs later failures at debug and reports the run once it recovers" do
    first = IOError.new("offline")
    second = IOError.new("still offline")
    record = ->(error) { Samagotchi::Log.exception(:context, "poller_crashed", error) }
    allow(Samagotchi::Log).to receive(:exception)
    allow(Samagotchi::Log).to receive(:debug)
    allow(Samagotchi::Log).to receive(:info)

    failures.failed!(first, &record)
    failures.failed!(second, &record)
    failures.ok!
    failures.ok!

    expect(Samagotchi::Log).to have_received(:exception).with(:context, "poller_crashed", first).once
    expect(Samagotchi::Log).to have_received(:debug).with(:context, "poller_crashed",
                                                          error: "IOError", msg: "still offline").once
    expect(Samagotchi::Log).to have_received(:info).with(:context, "poller_crashed_recovered", failures: 2).once
  end

  it "starts a new run after recovery and does nothing when no failures occurred" do
    error = IOError.new("offline")
    record = ->(caught) { Samagotchi::Log.exception(:context, "poller_crashed", caught) }
    allow(Samagotchi::Log).to receive(:exception)
    allow(Samagotchi::Log).to receive(:info)

    failures.ok!
    failures.failed!(error, &record)
    failures.ok!
    failures.failed!(error, &record)

    expect(Samagotchi::Log).to have_received(:exception).with(:context, "poller_crashed", error).twice
    expect(Samagotchi::Log).to have_received(:info).with(:context, "poller_crashed_recovered", failures: 1).once
  end
end
