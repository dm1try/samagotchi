# frozen_string_literal: true

require_relative "../background_thread"
require_relative "../log"

module Samagotchi
  module Plugin
    module ReloadAsk
      ON_RELOAD_SECONDS = 2
      Refusal = Data.define(:kind, :detail)

      module_function

      def call(block, change, limit: ON_RELOAD_SECONDS)
        thread = BackgroundThread.start("plugin-reload-check", area: :plugins, kind: :one_shot, report_on_exception: false) do
          block.call(change)
        end
        thread.join(limit)
        if thread.alive?
          Log.warn(:plugins, "plugin_reload_check_late", thread: thread.name, timeout_s: limit)
          return Refusal.new(kind: :check_timeout, detail: limit)
        end

        thread.value
        nil
      rescue ReloadRefused => e
        Refusal.new(kind: :check_refused, detail: e.message.to_s)
      rescue SignalException
        raise
      rescue Exception => e # rubocop:disable Lint/RescueException -- plugin checks must not escape the reload
        Refusal.new(kind: :check_error, detail: "#{e.class}: #{e.message}")
      end
    end
  end
end
