# frozen_string_literal: true

require "uri"
require_relative "../plugin/runtime"

module Samagotchi
  class Bridge
    # GET /session/:id/plugins[?bundle=NAME]: what runs in this worker's
    # plugins (Plugin::Runtime#state), the read `chi self plugins` makes
    # from a command of the session's own turn (WorkerLink::PLUGINS_FEATURE).
    # Owner-only: chi web has no route to it, so nobody reading through chi
    # web (a guest, a remote chi) reaches anything new. Mixed into Bridge
    # (@engine).
    #
    # Threads: answered on the request's connection thread with no lock of
    # the Bridge held (Bridge#dispatch takes none, unlike #handle_state's
    # event log); Runtime#state takes the runtime's mutex, which a reload's
    # switch holds for its length, so a read during a switch waits for it.
    module PluginsRoute
      # 200 {v: 1, plugins: [rows]} (Runtime::Row#to_wire), [] for a
      # session that loads no plugins; ?bundle=NAME adds versions: the
      # kept versions of NAME (Runtime#kept), [] when it kept none.
      # @return [Array(Hash, Integer, Hash)]
      def handle_plugins(_session_id, _body = nil, query = nil)
        runtime = @engine.plugin_runtime
        answer = { v: Plugin::Runtime::VERSION, plugins: runtime ? runtime.state.map(&:to_wire) : [] }
        bundle = plugins_query_bundle(query)
        answer[:versions] = runtime ? runtime.kept(bundle) : [] if bundle
        [{}, 200, answer]
      end

      private

      # The ?bundle= of a /plugins query, nil when none or unreadable.
      def plugins_query_bundle(query)
        name = URI.decode_www_form(query.to_s).to_h["bundle"].to_s.strip
        name.empty? ? nil : name
      rescue ArgumentError
        nil
      end
    end
  end
end
