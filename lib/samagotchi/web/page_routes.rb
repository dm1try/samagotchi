# frozen_string_literal: true

require "time"
require_relative "../pages"
require_relative "../pages/expect"
require_relative "../pages/launch"

module Samagotchi
  module Web
    # The pages routes, mixed into App (docs/internals/pages.md, chi web): the
    # list for the Pages list and the pages pill, a page as stored (opening runs
    # nothing), Refresh (one run through Pages::Launch, inside the request)
    # and Delete. All the owner's: a participant never sees pages. The name
    # is checked (Pages.valid_name?) before anything builds a path; one that
    # breaks the rule is no such page.
    module PageRoutes
      ROUTES = [
        ["GET", %r{\A/api/pages\z}, :handle_pages_list, :pages],
        ["GET", %r{\A/api/pages/([^/]+)\z}, :handle_page_show, :pages],
        ["POST", %r{\A/api/pages/([^/]+)/run\z}, :handle_page_run, :pages],
        ["DELETE", %r{\A/api/pages/([^/]+)\z}, :handle_page_delete, :pages]
      ].freeze

      # How much of a failed run's stderr the answer carries (its tail).
      STDERR_BYTES = 2048
      BAD_PARAMS = 'the body must be {"params": {name: value}, "pressed": true or false}, every name and value text; a run takes at most ' \
                   "#{Pages::MAX_PARAMS} params, each value at most #{Pages::MAX_CHOICE} characters"

      private

      # GET /api/pages: {pages: [{name, title, state, ran_at, failed_at,
      # changed, error_line, bundle}]}, by name (+bundle+: the bundle whose
      # page it is, Pages::Bundled; nil for the owner's own).
      def handle_pages_list(_req)
        rows = Pages::Store.list.map do |page|
          { name: page.name, title: page.title, state: page.state.to_s, ran_at: page.ran_at, failed_at: page.error&.at,
            changed: page.changed?, error_line: page.error&.line, bundle: page.bundle }
        end
        json_response(200, { pages: rows })
      end

      # GET /api/pages/NAME: the page as stored (#page_json); 404 page_missing.
      def handle_page_show(_req, name)
        return page_missing(name) unless Pages.valid_name?(name) && Pages.exists?(name)

        json_response(200, page_json(Pages::Store.read(name)))
      end

      # POST /api/pages/NAME/run: the page as after the run, with +stderr+
      # (its last STDERR_BYTES) when it failed. An optional body
      # {"params": {"days": "30"}} asks for values; no body asks for none
      # (an older cached app.js posts none). "pressed": true says the user
      # pressed a choice (#choice_pressed); a Refresh sends none. The run is lenient: a value or
      # name the script no longer has takes the default (Pages::Params).
      # 400 bad_params, 409 page_busy, 404 page_missing, 503 server_stopping
      # (chi web's stop ends the run: Launch's cancelled:, "the run was
      # stopped").
      def handle_page_run(req, name)
        return page_missing(name) unless Pages.valid_name?(name)

        params, pressed = run_request(request_body(req))
        return error_response(400, "bad_params", BAD_PARAMS) unless params

        running = @server_running
        result = Pages::Launch.run(name, timeout: Pages::TIMEOUT_SECONDS, cancelled: -> { !running.call },
                                         params: params, strict: false)
        return error_response(503, "server_stopping", "chi web is stopping; Refresh again") unless running.call

        choice_pressed(result, params) if pressed
        json = page_json(result.page)
        json[:stderr] = tail(result.stderr) unless result.ok?
        json_response(200, json)
      rescue Pages::Missing => e
        error_response(404, "page_missing", e.message)
      rescue Pages::Busy => e
        error_response(409, "page_busy", e.message)
      end

      # Tells the sessions that expect a choice on this page (chi page
      # expect) what it shows after a press's good run. Not when a choice asked for
      # is gone: the page's own toast says what ran instead. Never fails the
      # run's answer.
      def choice_pressed(result, asked)
        return unless result.ok?

        used = result.page.to_h.fetch(:params).to_h { |param| param.values_at("name", "value") }
        return unless asked.all? { |name, value| used[name] == value }

        Pages::Expect.push(result.page.name, access: session_access, state_dir: default_state_dir)
      rescue StandardError => e
        Log.exception(:web, "page_choice_failed", e)
      end

      # DELETE /api/pages/NAME: the script and its result. {removed: NAME};
      # 409 page_busy, 409 page_bundled (a bundle's page: Pages::FromBundle),
      # 404 page_missing.
      def handle_page_delete(_req, name)
        return page_missing(name) unless Pages.valid_name?(name)

        Pages::Store.remove(name)
        json_response(200, { removed: name })
      rescue Pages::Missing => e
        error_response(404, "page_missing", e.message)
      rescue Pages::Busy => e
        error_response(409, "page_busy", e.message)
      rescue Pages::FromBundle => e
        error_response(409, "page_bundled", e.message)
      end

      # A run's values and whether a press asked for it, from its raw body:
      # [{}, false] for an empty one; nil (400) for one that isn't a JSON
      # object, whose +pressed+ isn't a boolean, or whose +params+ (when there) isn't a
      # Hash of String => String within the caps a script could declare
      # anyway (Pages::MAX_PARAMS, MAX_CHOICE): the values go into one argv
      # JSON (Pages::Launch#command), and a huge body would fail the spawn
      # (E2BIG) with a 500. The raw body, not parse_json: that answers nil
      # for an empty body and malformed JSON alike.
      def run_request(raw)
        return [{}, false] if raw.strip.empty?

        body = parse_json(raw)
        return nil unless body.is_a?(Hash)

        pressed = body.fetch("pressed", false)
        return nil unless [true, false].include?(pressed)

        params = body.fetch("params", {})
        return nil unless params.is_a?(Hash) && params.all? { |key, value| value.is_a?(String) && key.is_a?(String) }
        return nil if params.size > Pages::MAX_PARAMS
        return nil if params.any? { |_name, value| value.size > Pages::MAX_CHOICE }

        [params, pressed]
      end

      def page_missing(name) = error_response(404, "page_missing", Pages::Missing.new(name).message)

      # A page for the view. +changed+: the result came from an older script
      # (Stored#changed?); +changed_after_failure+: the script differs from
      # the one that failed, so the view needs no sha. +script_changed_at+:
      # the script file's mtime. +bundle+: the bundle whose page it is (the
      # view offers no Delete), nil for the owner's own. +params+: the last
      # good run's parameters (Stored#params, [] for none; read through to_h:
      # no_body_params_spec takes any ".params" for Rack's body parse).
      # +expecting+: the sessions that expect a choice on it, {id, title}
      # (Pages::Expect). A text block carries
      # +html+ (sanitised) when Markdown rendering is available.
      def page_json(page)
        error = page.error
        { name: page.name, title: page.title, state: page.state.to_s, ran_at: page.ran_at, duration_ms: page.duration_ms,
          changed: page.changed?, bundle: page.bundle,
          changed_after_failure: !error.nil? && !error.script_sha.nil? && !page.current_sha.nil? &&
            error.script_sha != page.current_sha,
          script_changed_at: script_mtime(page.name),
          error: error && { message: error.message, line: error.line, at: error.at }, params: page.to_h.fetch(:params),
          expecting: Pages::Expect.sessions(page.name, state_dir: default_state_dir).map(&:to_h),
          blocks: page.blocks.map { |block| with_html(block) } }
      end

      def with_html(block)
        return block unless block.is_a?(Hash) && block["type"] == "text" && block["text"].is_a?(String)
        return block unless @markdown_renderer.available?

        block.merge("html" => @markdown_renderer.render(block["text"]))
      end

      def script_mtime(name)
        File.mtime(Pages.script_path(name)).utc.iso8601
      rescue SystemCallError
        nil
      end

      def tail(text)
        return text if text.bytesize <= STDERR_BYTES

        text.byteslice(-STDERR_BYTES, STDERR_BYTES).scrub("")
      end
    end
  end
end
