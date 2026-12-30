# frozen_string_literal: true

require "samagotchi/bundle_command/api_calls"
require "samagotchi/bundle_command/page_calls"
require "samagotchi/bundle_command/runtime"
require "samagotchi/bundle_manifest"
require "samagotchi/guardrails/verdict"
require "samagotchi/helper_launch"
require "samagotchi/hooks"
require "samagotchi/plugin/peer"
require "samagotchi/plugin/tool_spec"
require "samagotchi/testing/boundary"
require "samagotchi/this_chi"

# The plugin API as a list, one fact per line, read from the live classes:
# spec/fixtures/plugin_api_surface.txt is its checked-in copy
# (api_surface_spec compares the two). A new public method, keyword, event
# key or manifest key is in the list by itself; the lists here are only what
# is left out (INTERNAL) and what the code can't say (EXPERIMENTAL, VOTES,
# PEER_DEFINES, PEER_HELPERS, PEER_SEND_ID).
#
# Only names, argument positions and flags: nothing a Ruby version or a
# machine prints in its own way.
module ApiSurface
  FILE = File.expand_path("../fixtures/plugin_api_surface.txt", __dir__)
  COMMAND = "UPDATE_PROMPTS=1 bundle exec rspec spec/samagotchi/plugin/api_surface_spec.rb"

  HEADER = <<~TEXT.freeze
    # chi's plugin API, generated from the code. Don't edit or merge it by hand:
    # #{COMMAND}
    # How to change the API: docs/testing.md, The plugin API list.
    #
    # Not in the list, so not promised: argument names and defaults, blocks, the fields of returned objects
    # (ToolResult, Http::Response, Http::Stream, a session row, an invite, ctx.project), chi.replace_tools' #tool,
    # the test kit's own methods, values (the words of status:), the keys inside context: and targets:, and the
    # JavaScript of pages and frames.
    #
    # What a block is handed is in the list: a service as chi.service.…, the verdict's votes as
    # event.before_tool_call.guardrail.…, and the keys of a message (ctx.messages, ctx.sessions.read, an event's
    # messages:) as message.…; a message's other keys are chi's own.
    #
    # page.… is a page script's API. There the fields of what a call returns are in the list, and promised:
    # name[] is a row of the list that name returns.
  TEXT

  # Public in Ruby, but chi's own: a new public method is API unless it is here.
  INTERNAL = {
    "Plugin::Api" => %i[abort! audience_declarations check! command_entries commit! counts fail_closed? hook_entries init_entries
                        judgment_declarations names no_reload_why on_reload_check peer_names prompt_section_entries runs?
                        services start_eager! swapped_in! tool_source_entry tool_specs toolkit_entries
                        peer_source], # gone: it only raises
    "Plugin::Context" => %i[as_command with_event],
    "Plugin::Peer" => %i[clock=], # specs set it
    "Plugin::Service" => %i[bundle name running_process start], # the registry's and Running now's; start is #value
    "Pages::Runner::Collector" => %i[builder dsl params read_text?], # the runner reads them
    "Pages::Builder" => %i[data title]
  }.freeze
  # How any object prints itself.
  PRINTING = %i[inspect pretty_print to_s].freeze

  # What starts so may change in any release (docs/plugins.md says so).
  EXPERIMENTAL = ["chi.audience", "command.", "ctx.http", "ctx.messages(through:)", "ctx.panels", "ctx.secrets", "manifest.command", "manifest.message_actions",
                  "manifest.panels", "manifest.start_commands", "page.runtime.follow_ups", "page.runtime.guard_blocks", "page.runtime.turn_excerpts", "page.runtime.turns",
                  "name Samagotchi::Plugin::Http",
                  "name Samagotchi::Plugin::Secrets", "name Samagotchi::Testing"].freeze

  # What a hook does with event[:guardrail] (docs/hooks.md). Listed by hand:
  # most of Guardrails::Verdict's public methods are chi's own. decided_by:
  # is chi's own too.
  VOTES = %i[deny! ask! allow? ask? deny?].freeze

  # The private methods a Plugin::Peer subclass defines (docs/plugins.md, Stable for bundles).
  PEER_DEFINES = %i[post check_hint! paired_lines transport_line peer_dir setup_paragraph skill_substitutions skill_installed].freeze
  # The private method a subclass may call (the same list).
  PEER_HELPERS = %i[hook_chi].freeze
  # The one method of the class itself which that list names.
  PEER_SEND_ID = "Samagotchi::Plugin::Peer.send_id"

  module_function

  def text = "#{HEADER}#{lines.join("\n")}\n"

  # @return [Array<String>] sorted; "name", then its flags
  def lines
    (objects + events + votes + messages + manifest + names + peer + command + pages).uniq.map { |line| experimental(line) }.sort
  end

  # @return [Array<String>] the facts in the checked-in file
  def saved = File.readlines(FILE, chomp: true).reject { |line| line.start_with?("#") }

  # chi, ctx and the objects behind ctx.
  def objects
    calls = Samagotchi::BundleCommand::ApiCalls
    calls::ROOTS.flat_map do |root, owner|
      behind = calls::MEMBERS.fetch(owner).reject { |_, name| calls::ROOTS.value?(name) }
      public_calls(root, owner) + behind.flat_map { |member, name| public_calls("#{root}.#{member}", name) }
    end
  end

  def events
    payloads = Samagotchi::Hooks::Payloads
    own = payloads::BUILDERS.flat_map do |event|
      payloads.keys(event).map { |key| "event.#{event}.#{key}#{" sometimes" unless payloads.required(event).include?(key)}" }
    end
    # author: is there in a participant's turn only.
    own + payloads::RUNTIME.map { |key| "event.*.#{key}#{" sometimes" if key == :author}" }
  end

  def votes
    VOTES.flat_map do |name|
      parameters = Samagotchi::Guardrails::Verdict.instance_method(name).parameters
      signature("event.before_tool_call.guardrail.#{name}", parameters.reject { |_, keyword| keyword == :decided_by })
    end
  end

  # The keys of a message that are promised.
  def messages
    payloads = Samagotchi::Hooks::Payloads
    payloads::MESSAGE.keys.map { |key| "message.#{key}#{" sometimes" if payloads::MESSAGE_SOMETIMES.include?(key)}" }
  end

  def manifest = Samagotchi::BundleManifest::KEYS.map { |key| "manifest.#{key}" }

  # What the top level of a bundle's command (command:) has: args, and
  # runtime with the values it answers.
  def command
    answers = { "chi" => "ThisChi", "launch" => "HelperLaunch", "host_keys[]" => "BundleCommand::Runtime::HostKey" }
    ["command.args"] + public_calls("command.runtime", "BundleCommand::Runtime") +
      answers.flat_map { |member, owner| public_calls("command.runtime.#{member}", owner) }
  end

  # A page script's words, its ui, and runtime with the fields of all it returns.
  def pages
    calls = Samagotchi::BundleCommand::PageCalls
    calls::START.all.flat_map do |place|
      calls.class_named(place.owner)
      public_calls(place.path, place.owner)
    end
  end

  # The other names a bundle may use; a method's with its parameters.
  def names
    allowed = Samagotchi::Testing::Boundary::ALLOWED
    allowed.each { |entry| require entry.file }
    (allowed.map(&:name) + [PEER_SEND_ID]).flat_map do |name|
      owner, method = name.split(".")
      constant = Object.const_get(owner)
      method ? signature("name #{name}", constant.method(method).parameters) : ["name #{name}"]
    end
  end

  # The base class of the peer bundles: what it gives a subclass, what a
  # subclass defines, and the constants it reads from one.
  def peer
    base = Samagotchi::Plugin::Peer
    defines = (PEER_DEFINES + PEER_HELPERS).flat_map { |name| signature("peer.#{name}", base.instance_method(name).parameters) }
    public_calls("peer", "Plugin::Peer") + defines + peer_constants(base).map { |name| "peer::#{name}" }
  end

  # self.class::X, or peer::X after `peer = self.class`, in the sources of
  # the class and its parts.
  def peer_constants(base)
    sources = own_ancestors(base).map { |part| Object.const_source_location(part.name).first }
    sources.flat_map { |path| File.readlines(path).grep_v(/\A\s*#/).join.scan(/\b(?:self\.class|peer)::([A-Z][A-Z_]*)/).flatten }.uniq
  end

  def public_calls(prefix, owner)
    klass = Samagotchi.const_get(owner)
    methods = own_ancestors(klass).flat_map { |part| part.public_instance_methods(false) }.uniq
    (methods - PRINTING - INTERNAL.fetch(owner, [])).flat_map do |name|
      signature("#{prefix}.#{name}", parameters(klass, name))
    end
  end

  # The class and the modules it includes, without Ruby's own.
  def own_ancestors(klass) = klass.ancestors - Object.ancestors - Data.ancestors - [Enumerable]

  def parameters(klass, name)
    found = klass.instance_method(name).parameters
    return found unless klass == Samagotchi::Plugin::Api && name == :tool

    # chi.tool passes its keywords on; participant: is there only to be refused.
    passed_on = Samagotchi::Plugin::ToolSpec.method(:build).parameters.select { |kind, _| %i[key keyreq].include?(kind) }
    found.reject { |kind, _| kind == :keyrest } | passed_on.reject { |_, keyword| keyword == :participant }
  end

  # One line for the call and one per parameter: arguments by their place,
  # keywords by their name. No blocks: a method that only yields shows none.
  def signature(call, parameters)
    place = 0
    [call] + parameters.filter_map do |kind, name|
      case kind
      when :req then "#{call}(arg #{place += 1}) required"
      when :opt then "#{call}(arg #{place += 1})"
      when :rest then "#{call}(*)"
      when :keyreq then "#{call}(#{name}:) required"
      when :key then "#{call}(#{name}:)"
      when :keyrest then "#{call}(**)"
      end
    end
  end

  def experimental(line) = line.start_with?(*EXPERIMENTAL) ? "#{line} experimental" : line
end
