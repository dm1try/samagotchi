# frozen_string_literal: true

require "spec_helper"
require_relative "../../support/api_surface"
require_relative "../../../script/release/release_tools"
require "samagotchi/bundle_command/check"

# Every name of the plugin API's list that `chi bundle check` holds against a
# bundle's requires_chi has its release in SINCE, or stands in AS_OLD here: a
# new name in neither would pass on a chi that doesn't have it.
RSpec.describe "The plugin API's SINCE" do
  # What came with the name it stands under: that one's entry says since when.
  # Under chi and ctx itself: what the first tag (v0.2.0) has. From the tags;
  # a name added from now on goes in SINCE, not here.
  as_old = {
    "chi" => "command command(anytime:) ctx init init(failed:) init(provides_tools:) init(quiet:) init(timeout:) on on(priority:) replace_tools " \
             "service service(eager:) service.on_stop service.running? service.state service.stop service.value " \
             "tool tool(label:) tool(params:) tool(preview:) tool(schema:) tool(targets:) tools_changed!",
    "chi.annotation" => "(send:) (template:)",
    "chi.audience" => "(seed:)",
    "chi.judgment" => "(negative:) (positive:)",
    "chi.tool_source" => "(label:) (prefix:) (wait:)",
    "chi.toolkit" => "(add:) (base:) (remove:)",
    "ctx" => "ask_model ask_model(cancel:) ask_model(max_tokens:) ask_model(system:) ask_model(timeout:) " \
             "ask_user ask_user(allow_freeform:) ask_user(header:) bundle cancelled? card card(actions:) card(body:) card(id:) card(level:) " \
             "cwd data_dir log log.debug log.error log.info log.warn messages messages_partial? notify notify(level:) repo_root session_id " \
             "sessions sessions.fork sessions.fork(prompt:) sessions.fork(title:) sessions.read sessions.send settings",
    "ctx.chips" => "list remove set set(actions:) set(at:) set(body:) set(dot:) set(state:) set(title:)",
    "ctx.context" => "attach attach(cmd:) attach(every_seconds:) attach(hint:) attach(name:) attach(url:) attach(why:) declined? list",
    "ctx.context.decline" => "(name:) (url:)",
    "ctx.context.propose" => "(cmd:) (describe:) (mentions:) (name:) (url:)",
    "ctx.conversation" => "edit edit(dry_run:) entries entries(kind:) restore",
    "ctx.cost" => "estimated known known? reported side total",
    "ctx.grants" => "invite invite(cap:) invite(expires:) invite(identity:) list revoke set_cap terms usage",
    "ctx.http" => "get get(cancel:) get(headers:) get(timeout:) post_json post_json(cancel:) post_json(headers:) post_json(timeout:) " \
                  "request request(body:) request(cancel:) request(headers:) request(timeout:)",
    "ctx.http.stream" => "(body:) (cancel:) (headers:) (timeout:)",
    "ctx.judgments" => "acted label label(by:) label(question:) label(strength:)",
    "ctx.panels" => "list refresh remove set set(dot:) set(state:) set(title:)",
    "ctx.panes" => "alive? find open paste paste(enter:) show",
    "ctx.peers" => "last_message left_behind link message message(box:)",
    "ctx.peers.pair" => "(peer_session:)",
    "ctx.reply" => "(actions:) (body:) (rows:) (secret:) (title:) (warn:)",
    "ctx.secrets" => "backend delete delete(timeout:) get set set(timeout:) update update(timeout:)",
    "ctx.sessions.children" => "(all:)",
    "ctx.sessions.list" => "(changed_since:)",
    "ctx.sign_in" => "(button:) (cancel:) (path:) (port:) (timeout:)",
    "ctx.usage" => "active_minutes active_ms steps tool_calls tool_calls_by_tool tool_ms_by_tool turns",
    # As old as the manifest's pages:.
    "page" => "page runtime runtime.schedules ui.table ui.table(format:) ui.table(key:) ui.table(total:) ui.text ui.walk",
    "page.param" => "(label:)",
    "page.runtime.sessions" => "(project:)",
    "page.runtime.turn_excerpts" => "(include_text:)",
    "page.runtime.follow_ups" => "(days:) (project:)",
    "page.runtime.guard_blocks" => "(days:) (include_text:) (project:)",
    "page.runtime.turns" => "(days:) (include_text:) (project:)",
    # In the first tag too, but for requires_chi_next: only the release tooling reads that one.
    "manifest" => "name version scope description files hooks trust_level plugin requires_chi requires_chi_next needs"
  }.flat_map { |parent, names| names.split.map { |name| name.start_with?("(") ? "#{parent}#{name}" : "#{parent}.#{name}" } }

  # The rest of the list: check holds none of it against requires_chi. An
  # event an older chi doesn't fire is no error, and the other names are
  # read by the boundary scan, which knows no releases.
  no_floor = %w[command event message name peer peer::]

  api = Samagotchi::Plugin::Api::SINCE
  manifest = Samagotchi::BundleManifest::SINCE.transform_keys { |key| "manifest.#{key}" }
  # The tables' names that wait for their release in the "# Unreleased" comment.
  root = File.expand_path("../../..", __dir__)
  waiting = [ReleaseTools::PLUGIN_API, ReleaseTools::MANIFEST_KEYS].flat_map do |file|
    names = ReleaseTools.release_since(File.read(File.join(root, file)), "9.9.9").last
    file == ReleaseTools::MANIFEST_KEYS ? names.map { |name| "manifest.#{name}" } : names
  end
  dated = [*api.keys, *manifest.keys, *waiting]

  # A call as SINCE has it: check reads it without its "?", "!" or "=".
  key = ->(name) { name.sub(/[?!=]\z/, "") }

  # The list's lines this is about, as names. An argument goes with its call,
  # so does a keyword the call can't be made without; a field a page's read
  # returns goes with the read.
  names = ApiSurface.lines.filter_map do |line|
    name, *flags = line.sub(/\(arg \d+\).*/, "").split
    next if no_floor.include?(name[/\A[a-z]+(?:::)?/]) || name.end_with?("(*)", "(**)")
    next if name.include?("(") && flags.include?("required")
    next if name.match?(/\Apage\.runtime\.\w+[.{\[]/)

    name
  end.uniq

  it "has every name of the list, but those as old as what they stand under" do
    # event[:notify] takes it too, so its entry has no call.
    missing = (names - as_old - ["ctx.notify(fallback_for:)"]).reject { |name| dated.include?(key.call(name)) }

    expect(missing).to eq([]), "no release for #{missing.join(", ")}: add it to the \"# Unreleased\" comment of Plugin::Api::SINCE " \
                               "(a manifest key: BundleManifest::SINCE), docs/testing.md, The plugin API list"
  end

  it "has no stale name in the spec's own list, and none twice" do
    expect(as_old - names).to eq([])
    expect(as_old.select { |name| dated.include?(key.call(name)) }).to eq([])
  end

  it "says each call as check reads it from a source, and each is in the list" do
    calls = [*api.keys, *waiting].grep(/\A(?:chi|ctx)\./)
    unread = calls.reject { |call| call.include?("(") || call[Samagotchi::BundleCommand::Check::API_CALL] == call }
    listed = ApiSurface.lines.map { |line| key.call(line.split.first) }

    expect(unread).to eq([])
    expect([*calls, *api.keys.grep(/\Apage\./)] - listed).to eq([])
  end
end
