# frozen_string_literal: true

require "time"
require_relative "../context_candidates"
require_relative "../context_change"
require_relative "../context_command"
require_relative "../context_providers"
require_relative "../context_sources"
require_relative "../session_bundles"

module Samagotchi
  module Web
    # Attached context (ContextSources): the session bar's chips, and chi
    # context from another machine (SessionAccess::Remote), mixed into App.
    # A source's command isn't shown (the page may be on a phone over the
    # LAN), and the web adds a URL only, through an installed bundle's
    # provider (ContextProviders): never a command.
    module ContextRoutes
      # What POST /api/sessions/:id/context takes.
      CONTEXT_ADD_BODIES = "give {url, why}, {name, push: true, why, hint} or {name, cmd, every, why, hint}"

      private

      # GET /api/sessions/:id/context: the sources this session sees, muted
      # ones marked, with what the chips show, never a command. ?full=1
      # (chi context ls from another machine, SessionAccess::Remote): each
      # source as it was added too, its command included (#context_row), and
      # a project's source a session's own of its name shadows, marked
      # shadowed, and the session's candidates with their status. +chips+:
      # the bundles' own chips (PluginChipRows); +panels+: their declared
      # session_bar panels the principal sees (PluginPanelRows);
      # +message_actions+: their buttons on an answer (MessageActionRows).
      def handle_context_list(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        own = ContextSources.session_location(id, state_dir: default_state_dir)
        subs = own.subscriptions
        full = truthy_param?(req.GET["full"])
        labels = context_group_labels
        bundles = SessionBundles.of(session)
        rows = attached_context(session, shadowed: full).map { |attached| context_row(attached, own, subs, full: full, labels: labels) }
        body = { session_id: id, out_bundles: bundles.out, sources: rows, can_add_url: ContextProviders.any?, chips: plugin_chip_rows(id, bundles: bundles),
                 panels: plugin_panel_rows(principal(req), slot: "session_bar", bundles: bundles, session_id: id),
                 message_actions: message_action_rows(principal(req), bundles: bundles) }
        # The candidates too, for chi context ls (no UI shows them yet).
        if full
          body[:candidates] = ContextCandidates.with_status(id, project_root: session.project_root, project_id: session.project_id,
                                                            state_dir: default_state_dir)
                                               .map { |candidate, status| candidate.to_h.merge("name" => candidate.name, "status" => status) }
        end

        json_response(200, body)
      end

      # GET /api/sessions/:id/context/:name: one source with its text
      # (?full=1: as the list's).
      def handle_context_show(req, id, name)
        session = @session_class.load(id, state_dir: default_state_dir)
        attached = find_context(session, name) or return error_response(404, "context_missing", "no source #{name[0, 40]}")
        own = ContextSources.session_location(id, state_dir: default_state_dir)
        row = context_row(attached, own, own.subscriptions, full: truthy_param?(req.GET["full"]), labels: context_group_labels)
        json_response(200, row.merge(text: attached.snapshot.text))
      end

      # POST /api/sessions/:id/context: a source attached to this session.
      # {url, why, hint}: the one an installed bundle's provider makes of
      # +url+ (the page's only kind). As chi context add: {name, push: true,
      # why, hint}, a source chi context push fills, or {name, cmd, every,
      # why, hint}, a command chi runs every so often. added_by: "cli" or
      # "agent" (chi context's), else "web". movable (any kind; optional):
      # whether a continue or a fork takes it (Source#movable?). 201
      # {status: "attached", name, movable: the source's, derived when not
      # given}; 400 invalid_json or invalid_source (a bad name, every or
      # movable), 422 not_a_url or no_provider, 409 exists.
      def handle_context_add(req, id)
        session = @session_class.load(id, state_dir: default_state_dir)
        body = parse_json(request_body(req))
        return error_response(400, "invalid_json", CONTEXT_ADD_BODIES) unless body.is_a?(Hash)
        unless [nil, true, false].include?(body["movable"])
          return error_response(400, "invalid_source", "movable is true or false")
        end
        return context_add_named(id, body) if body.key?("name")
        return error_response(400, "invalid_json", CONTEXT_ADD_BODIES) unless body["url"].is_a?(String)

        url = body["url"].strip
        return error_response(422, "not_a_url", "give an http(s) URL") unless url.match?(%r{\Ahttps?://\S+\z})

        resolved = ContextProviders.resolve(url)
        return error_response(422, "no_provider", "no installed bundle resolves #{url[0, 200]}") unless resolved

        own = ContextSources.session_location(session.id, state_dir: default_state_dir)
        source = ContextChange.under(session.id, state_dir: default_state_dir) do
          own.add(web_source(resolved, body, own.scope))
        end
        json_response(201, { status: "attached", name: resolved.name, movable: source.movable? })
      rescue ContextProviders::Invalid => e
        error_response(422, "no_provider", e.message)
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      rescue ContextSources::Invalid => e
        error_response(409, "exists", e.message)
      end

      # A --push or --cmd source (chi context add NAME), checked as chi
      # context checks it, attached through SessionAccess::Local.
      def context_add_named(id, body)
        name, cmd, push, every = body.values_at("name", "cmd", "push", "every")
        unless name.is_a?(String) && ((push == true) ^ cmd.is_a?(String)) && (every.nil? || every.is_a?(Integer))
          return error_response(400, "invalid_json", CONTEXT_ADD_BODIES)
        end
        return error_response(400, "invalid_source", "every is for a cmd source") if push && every
        return error_response(400, "invalid_source", "cmd is empty") if cmd && cmd.strip.empty?

        source = begin
          ContextSources.check_name!(name)
          ContextSources::Source.new(name: name, cmd: cmd, every_seconds: ContextSources.check_every!(every),
                                     why: context_line(body["why"]), hint: context_line(body["hint"]), scope: nil,
                                     added_by: context_added_by(body), created_at: Time.now.utc.iso8601,
                                     movable: body["movable"])
        rescue ContextSources::Invalid => e
          return error_response(400, "invalid_source", e.message)
        end
        session_access.context_add(context_target(id), source)
        json_response(201, { status: "attached", name: name, movable: source.movable? })
      end

      def context_line(value) = ContextSources.one_line(value.is_a?(String) ? value : nil, ContextSources::LINE_MAX_CHARS)
      def context_added_by(body) = %w[cli agent].include?(body["added_by"]) ? body["added_by"] : "web"

      def web_source(resolved, body, scope)
        ContextSources::Source.new(name: resolved.name, cmd: resolved.cmd, every_seconds: resolved.every_seconds,
                                   why: context_line(body["why"]) || resolved.why,
                                   hint: context_line(body["hint"]) || resolved.hint, scope: scope,
                                   added_by: context_added_by(body), created_at: Time.now.utc.iso8601,
                                   provider: resolved.bundle, movable: body["movable"])
      end

      # DELETE /api/sessions/:id/context/:name: the session's own source is
      # detached; a project's is muted for this session only (the page's
      # ×). With ?own=1 (chi context rm) only the session's own is
      # detached: a project's is 409 project_source, as chi context rm
      # refuses it.
      def handle_context_delete(req, id, name)
        return context_remove_own(id, name) if truthy_param?(req.GET["own"])

        session = @session_class.load(id, state_dir: default_state_dir)
        attached = find_context(session, name) or return error_response(404, "context_missing", "no source #{name[0, 40]}")
        if attached.location.session?
          ContextChange.under(id, state_dir: default_state_dir) { attached.location.remove(attached.name) }
          json_response(200, { status: "detached", name: attached.name })
        else
          ContextSources.session_location(id, state_dir: default_state_dir).mute(attached.name)
          json_response(200, { status: "muted", name: attached.name })
        end
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      end

      def context_remove_own(id, name)
        case session_access.context_remove(context_target(id), name)
        when :removed then json_response(200, { status: "detached", name: name })
        when :project
          error_response(409, "project_source", ContextCommand.project_source_message(name))
        else error_response(404, "context_missing", "no source #{name[0, 40]}")
        end
      rescue ContextSources::Held => e
        error_response(423, "context_busy", e.message)
      rescue ContextSources::Invalid
        error_response(404, "context_missing", "no source #{name[0, 40]}")
      end

      def attached_context(session, shadowed: false)
        ContextSources.attached(session.id, project_root: session.project_root, project_id: session.project_id,
                                            state_dir: default_state_dir, shadowed: shadowed)
      end

      # @return [ContextSources::Attached, nil]
      def find_context(session, name)
        ContextSources.check_name!(name)
        attached_context(session).find { |attached| attached.name == name }
      rescue ContextSources::Invalid
        nil
      end

      # A source's row: what the page's chips show; provider: its bundle
      # (Source#provider), group: that bundle's context_group label (null:
      # none; +labels+ reads a bundle once per request). +full+ (chi context
      # ls and show from another machine, SessionAccess::Remote): also the
      # source as it was added (source: Source#to_h, its command too) and
      # the snapshot (Snapshot#to_h without its text), and shadowed.
      def context_row(attached, own, subs, full: false, labels: context_group_labels)
        source = attached.source
        snapshot = attached.snapshot
        row = { name: source.name, scope: source.scope, kind: source.push? ? "push" : "cmd", every_seconds: source.every_seconds,
                why: source.why, hint: snapshot.hint || source.hint, summary: snapshot.summary, error: snapshot.error,
                fetched_at: snapshot.fetched_at, has_text: snapshot.text?, muted: own.muted?(source.name),
                unread: source.unread?(snapshot, subs[source.name]),
                provider: source.provider, group: source.provider && labels[source.provider] }
        return row unless full

        row.merge(source: source.to_h, snapshot: snapshot.to_h.except("text", :text), shadowed: attached.shadowed)
      end

      # Each bundle's context_group label, read once for the hash's life (a request).
      def context_group_labels = Hash.new { |labels, bundle| labels[bundle] = ContextProviders.group_label(bundle) }
    end
  end
end
