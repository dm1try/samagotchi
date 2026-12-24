# frozen_string_literal: true

require_relative "command"

# `chi desktop …` is `chi bundle run desktop …`, which loads this file with
# runtime and args at its top level (docs/plugins.md, "A terminal command").
chi_runtime = runtime
exit ChiDesktop::Command.new(args, platform: ->(register:) { ChiDesktop::MacOS.from_runtime(chi_runtime, register: register) }).run
