# frozen_string_literal: true

require_relative "tool_spec"

module Samagotchi
  module Plugin
    # Switch one bundle's plugin to a new build: each registry in scope
    # swaps the bundle's entries in its own locked step, in this order:
    # commands (Commands::Registry#swap_source: in the old ones' place),
    # tools (ToolSpec.swap, then Tools::Registry#refresh_index_loaded!),
    # hooks (Hooks::Registry#swap_bundle). A raise at any step puts back what
    # the steps before it did, in reverse, so every registry holds what it
    # held before (commands in their old order), and raises.
    #
    # Only hooks, commands, tools and their annotations: a plugin with
    # services, init tasks, toolkits, prompt sections, a tool source,
    # peers, audiences or judgments is the caller's to refuse
    # (Api#counts) before it gets here. What the Engine does after a switch
    # (publish the tools, rebuild the prompts, drop the old namespace) is
    # its own.
    module Swap
      # +commands_removed+ and +hooks_removed+: what the registries handed
      # back (the old version's entries); +tools_changed+: a declared tool
      # changed (ToolSpec.swap's changed:); +skipped+: a tool another source
      # holds, left out.
      Result = Data.define(:commands_removed, :hooks_removed, :tools_changed, :skipped)

      module_function

      # @param registries [Registries] the Engine's (commands, tools, hooks)
      # @param api [Api] the new version's, built with reload: true and not
      #   committed (Loader.build)
      # @return [Result]
      # @raise [Exception] whatever a step raised, after undoing the others
      def call(registries, bundle:, api:)
        undo = []
        api.check!
        commands = registries.commands.swap_source(bundle, api.command_entries)
        undo << -> { registries.commands.restore_source(bundle, commands) }
        tools = ToolSpec.swap(registries.tools, bundle, api.tool_specs, api.ctx)
        undo << tools[:undo]
        index = registries.tools.refresh_index_loaded!(bundle)
        undo << -> { registries.tools.index = index }
        hooks = registries.hooks.swap_bundle(bundle, api.hook_entries)
        api.swapped_in!
        Result.new(commands_removed: commands.map(&:last), hooks_removed: hooks.map(&:last), tools_changed: tools[:changed],
                   skipped: tools[:skipped])
      rescue Exception # rubocop:disable Lint/RescueException -- a switch that fails half way changes nothing
        undo.reverse_each(&:call)
        raise
      end

      # Take +bundle+'s plugin out (a test bundle's /reload NAME --out):
      # the same three steps with nothing on the new side, and the same
      # undo. Core's fallback a command of it replaced is not put back (the
      # caller refuses such a bundle: Commands::Registry#fallback_names).
      # @return [Result]
      # @raise [Exception] whatever a step raised, after undoing the others
      def out(registries, bundle:)
        undo = []
        commands = registries.commands.swap_source(bundle, [])
        undo << -> { registries.commands.restore_source(bundle, commands) }
        tools = ToolSpec.swap(registries.tools, bundle, [], nil)
        undo << tools[:undo]
        index = registries.tools.refresh_index_loaded!(bundle)
        undo << -> { registries.tools.index = index }
        hooks = registries.hooks.swap_bundle(bundle, [])
        Result.new(commands_removed: commands.map(&:last), hooks_removed: hooks.map(&:last), tools_changed: tools[:changed],
                   skipped: [])
      rescue Exception # rubocop:disable Lint/RescueException -- an out that fails half way changes nothing
        undo.reverse_each(&:call)
        raise
      end
    end
  end
end
