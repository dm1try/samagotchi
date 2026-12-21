# frozen_string_literal: true

module Samagotchi
  # The outcome of a session's spawn-time canonical notice batch. saved_lines
  # are confirmed in cards.json; fallback_lines are the attempted lines that
  # were not, and model_warning is the warning the create response/CLI prints.
  # These values are transient session state, never session.json fields.
  SpawnNoticeResult = Data.define(:saved_lines, :fallback_lines, :model_warning) do
    def initialize(saved_lines: [], fallback_lines: [], model_warning: nil)
      super(saved_lines: self.class.send(:line_array, saved_lines),
            fallback_lines: self.class.send(:line_array, fallback_lines), model_warning: model_warning)
    end

    def self.empty = new

    def self.from_session(session)
      new(saved_lines: (session.notice_lines if session.respond_to?(:notice_lines)),
          fallback_lines: (session.notice_fallback_lines if session.respond_to?(:notice_fallback_lines)),
          model_warning: session.model_warning)
    end

    # Read the small create-scoped metadata without trusting a later CardStore.
    # nil means missing or malformed metadata, which callers treat as legacy.
    def self.from_h(data)
      return nil unless data.is_a?(Hash)
      return nil unless data.key?("saved_lines") && data.key?("fallback_lines") && data.key?("model_warning")
      return nil unless data["saved_lines"].is_a?(Array) && data["saved_lines"].all?(String)
      return nil unless data["fallback_lines"].is_a?(Array) && data["fallback_lines"].all?(String)
      return nil unless data["model_warning"].nil? || data["model_warning"].is_a?(String)

      new(saved_lines: data["saved_lines"], fallback_lines: data["fallback_lines"], model_warning: data["model_warning"])
    end

    def with_model_warning(warning)
      self.class.new(saved_lines: saved_lines, fallback_lines: fallback_lines, model_warning: warning)
    end

    def self.line_array(value)
      return [] unless value.is_a?(Array) && value.all?(String)

      value.map(&:dup).freeze
    end
    private_class_method :line_array
  end
end
