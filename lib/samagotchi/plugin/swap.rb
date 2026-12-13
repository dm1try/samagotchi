# frozen_string_literal: true

require_relative "tool_spec"

module Samagotchi
  module Plugin
    # Switch one bundle's plugin to a new build: each registry in scope
    # swaps the bundle's entries in its own locked step, in this order:
    # commands (Commands::Registry#swap_source: in the old ones' place),
    # tools (ToolSpec.swap, then Tools::Registry#refresh_index_loaded!),
    # prompt sections (PromptSections#swap_bundle, the old last good texts
    # dropped), toolkits (Toolkit::PluginKits#swap_bundle), peers
    # (PeerRegistry#swap_bundle), services, init tasks, tool source,
    # hooks (Hooks::Registry#swap_bundle). A raise at any step
    # puts back what the steps before it did, in reverse, so every registry
    # holds what it held before (commands in their old order), and raises.
    #
    # Only hooks, commands, tools, their annotations, prompt sections,
    # toolkits and peers: a plugin with services, init tasks, a tool source,
    # audiences or judgments is the caller's to refuse (Api#counts) before
    # it gets here. What the Engine does after a switch (publish the tools,
    # rebuild the prompts when a declared tool or a prompt text changed,
    # drop the old namespace) is its own.
    module Swap
      # +commands_removed+ and +hooks_removed+: what the registries handed
      # back (the old version's entries); +tools_changed+: a declared tool
      # changed (ToolSpec.swap's changed:); +skipped+: a tool another source
      # holds, left out.
      Result = Data.define(:commands_removed, :hooks_removed, :tools_changed, :skipped, :services_removed, :init_tasks, :init_removed,
                           :judgments_removed, :audiences_removed)

      module_function

      # @param registries [Registries] the Engine's (commands, tools, hooks)
      # @param api [Api] the new version's, built with reload: true and not
      #   committed (Loader.build)
      # @param seeds [Hash{String => String, nil}] each new section's text as
      #   the reload read it (PromptSections.strict): its seed
      # @return [Result]
      # @raise [Exception] whatever a step raised, after undoing the others
      def call(registries, bundle:, api:, seeds: {})
        undo = []
        api.check!
        commands = registries.commands.swap_source(bundle, api.command_entries)
        undo << -> { registries.commands.restore_source(bundle, commands) }
        tools = ToolSpec.swap(registries.tools, bundle, api.tool_specs, api.ctx)
        undo << tools[:undo]
        index = registries.tools.refresh_index_loaded!(bundle)
        undo << -> { registries.tools.index = index }
        entries = api.prompt_section_entries.map { |item| item.merge(seed: seeds[item[:name]]) }
        undo << swap_sections(registries, bundle, entries)
        if registries.toolkits
          kits = registries.toolkits.swap_bundle(bundle, api.toolkit_entries)
          undo << -> { registries.toolkits.restore_bundle(bundle, kits) }
        end
        if registries.peer_registry
          peers = registries.peer_registry.swap_bundle(bundle, api.peer_names)
          undo << -> { registries.peer_registry.restore_bundle(bundle, peers) }
        end
        services = registries.services.swap_bundle(bundle, api.services)
        undo << -> { registries.services.restore_bundle(bundle, services) }
        init_removed = []
        init_tasks = []
        if registries.plugin_tasks
          init_tasks = api.init_entries
          init_removed = registries.plugin_tasks.swap_bundle(bundle, init_tasks)
          undo << -> { registries.plugin_tasks.restore_bundle(bundle, init_removed) }
        end
        if registries.tool_index
          source = registries.tool_index.swap_source(bundle, api.tool_source_entry)
          undo << -> { registries.tool_index.restore_source(bundle, source) }
        end
        judgments = registries.judgments&.swap_bundle(bundle, api.judgment_declarations) || []
        undo << -> { registries.judgments.restore_bundle(bundle, judgments) } if registries.judgments
        audiences = registries.audiences&.swap_bundle(bundle, api.audience_declarations) || []
        undo << -> { registries.audiences.restore_bundle(bundle, audiences) } if registries.audiences
        hooks = registries.hooks.swap_bundle(bundle, api.hook_entries)
        api.swapped_in!
        Result.new(commands_removed: commands.map(&:last), hooks_removed: hooks.map(&:last), tools_changed: tools[:changed],
                   skipped: tools[:skipped], services_removed: services, init_tasks: init_tasks, init_removed: init_removed,
                   judgments_removed: judgments, audiences_removed: audiences)
      rescue Exception # rubocop:disable Lint/RescueException -- a switch that fails half way changes nothing
        undo.reverse_each(&:call)
        raise
      end

      # Take +bundle+'s plugin out (a test bundle's /reload NAME --out):
      # the same steps with nothing on the new side, and the same
      # undo. Core's fallback a command of it replaced comes back
      # (Commands::Registry#swap_source).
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
        undo << swap_sections(registries, bundle, [])
        if registries.toolkits
          kits = registries.toolkits.swap_bundle(bundle, [])
          undo << -> { registries.toolkits.restore_bundle(bundle, kits) }
        end
        if registries.peer_registry
          peers = registries.peer_registry.swap_bundle(bundle, [])
          undo << -> { registries.peer_registry.restore_bundle(bundle, peers) }
        end
        services = registries.services.swap_bundle(bundle, [])
        undo << -> { registries.services.restore_bundle(bundle, services) }
        init_removed = []
        if registries.plugin_tasks
          init_removed = registries.plugin_tasks.swap_bundle(bundle, [])
          undo << -> { registries.plugin_tasks.restore_bundle(bundle, init_removed) }
        end
        if registries.tool_index
          source = registries.tool_index.swap_source(bundle, nil)
          undo << -> { registries.tool_index.restore_source(bundle, source) }
        end
        judgments = registries.judgments&.swap_bundle(bundle, []) || []
        undo << -> { registries.judgments.restore_bundle(bundle, judgments) } if registries.judgments
        audiences = registries.audiences&.swap_bundle(bundle, []) || []
        undo << -> { registries.audiences.restore_bundle(bundle, audiences) } if registries.audiences
        hooks = registries.hooks.swap_bundle(bundle, [])
        Result.new(commands_removed: commands.map(&:last), hooks_removed: hooks.map(&:last), tools_changed: tools[:changed],
                   skipped: [], services_removed: services, init_tasks: [], init_removed: init_removed, judgments_removed: judgments,
                   audiences_removed: audiences)
      rescue Exception # rubocop:disable Lint/RescueException -- an out that fails half way changes nothing
        undo.reverse_each(&:call)
        raise
      end

      # The prompt sections' step (none without a PromptSections:
      # plugins: false): its undo.
      def swap_sections(registries, bundle, entries)
        sections = registries.prompt_sections or return -> {}

        old = sections.swap_bundle(bundle, entries)
        -> { sections.restore_bundle(bundle, old) }
      end
    end
  end
end
