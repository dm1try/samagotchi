# frozen_string_literal: true

# Every hook event an example fires holds the kinds of values its table says
# (Hooks::Payloads::VALUES): the table is what the bundle test kit refuses
# other values by, so a fire site that starts to send a new word or a nil
# fails here, not in a bundle's test. Registry#fire and #fire_each are
# wrapped; the event is looked at before the hooks may change it. A wrong
# value is noted and spec_helper's around hook fails the example after it: a
# raise here would be swallowed where the fire site rescues what a hook
# raises. An event fired in a child process, a fork's too, isn't seen.
module SpecHookValues
  @wrong = []
  @mutex = Mutex.new

  module_function

  # Wraps the registry once it is there. It never loads it: a spec whose own
  # requires miss samagotchi/hooks must still fail.
  def install
    return if @installed || !defined?(Samagotchi::Hooks::Registry)

    Samagotchi::Hooks::Registry.prepend(Fire)
    @installed = true
  end

  # Without the builders' file loaded no fire site built the event.
  def check(name, event)
    return unless event.is_a?(Hash) && defined?(Samagotchi::Hooks::Payloads)

    wrong = Samagotchi::Hooks::Payloads.wrong_values(name, event)
    @mutex.synchronize { @wrong.concat(wrong) } if wrong.any?
  end

  # The sentences noted since the last call, or nil.
  def take
    wrong = @mutex.synchronize { @wrong.slice!(0..) }
    "#{wrong.uniq.join("\n")}\n(Hooks::Payloads::VALUES: a fake's value to fix, or a new one chi sends to add there)" if wrong.any?
  end

  module Fire
    def fire(name, event)
      SpecHookValues.check(name, event)
      super
    end

    def fire_each(name, event)
      SpecHookValues.check(name, event)
      super
    end
  end
end
