# frozen_string_literal: true

# Most specs still build their Engine on the native loop, so each of their
# first turns would carry NativeLoopNotice's line. It is said only in examples
# tagged :native_loop_notice (native_loop_notice_spec.rb). A chi a spec spawns
# says it. Goes with the native loop, or once the specs run on the chat loop.
module QuietNativeLoopNotice
  class << self
    attr_accessor :said

    # Before each example: the class may load with any spec file.
    def prepare(example)
      Samagotchi::NativeLoopNotice.prepend(self) if defined?(Samagotchi::NativeLoopNotice)
      self.said = example.metadata[:native_loop_notice]
    end
  end

  def turn_started(target)
    super if QuietNativeLoopNotice.said
  end
end

RSpec.configure { |config| config.before { |example| QuietNativeLoopNotice.prepare(example) } }
