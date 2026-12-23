# frozen_string_literal: true

require_relative "config"

module Samagotchi
  # The model a record names: the one that answered, else the one the request
  # named; never a moving word (`served`, `main:served`), which says another
  # model tomorrow. No request, no config read, never raises.
  #
  # +id+ [String, nil] the model's name, nil while it isn't known
  # +asked+ [String, nil] the name the request carried, nil when unknown
  # +configured+ [String, nil] the configured text. Never promoted to +id+: it
  #   may be an alias, and only the caller knows; a caller passes +asked+ only
  #   for a name that went on the wire or was resolved.
  AnsweredModel = Data.define(:id, :asked, :configured) do
    # @param answered [String, nil] the reply's name
    # @param asked [String, nil]
    # @param configured [String, nil]
    # @return [AnsweredModel]
    def self.of(answered: nil, asked: nil, configured: nil)
      asked = named(asked)
      new(id: named(answered) || asked, asked: asked, configured: text(configured))
    end

    # From what a System 1 backend told the ask's observer
    # (SystemOne::HttpBackend#ask). Nothing told: an explicit
    # system_one.model is sent as written, so it is the name asked.
    # @param facts [Hash] model:, served_model:
    # @param configured [String, nil] system_one.model, else the use's own
    def self.told(facts, configured:)
      of(answered: facts[:served_model], asked: facts[:model] || configured, configured: configured)
    end

    # Whether +ref+ is `served` or `<host>:served`, in any case.
    def self.moving?(ref) = ref.to_s.scrub.strip.match?(/\A(?:[^:]+:)?#{ConfigFile::SERVED_WORD}\z/io)

    def self.text(value)
      text = value.to_s.scrub.strip
      text unless text.empty?
    end
    private_class_method :text

    def self.named(value) = moving?(value) ? nil : text(value)
    private_class_method :named

    # A record's fields: +key+ (nil when unknown), <key>_asked when the reply
    # named another id than the request, <key>_configured when the configured
    # text isn't the id, <key>_unknown: true without an id (a log that drops
    # nil fields would say nothing).
    # @return [Hash{Symbol => Object}]
    def to_fields(key = :model)
      fields = { key => id }
      fields[:"#{key}_asked"] = asked if asked && asked != id
      fields[:"#{key}_configured"] = configured if configured && configured != id
      fields[:"#{key}_unknown"] = true if id.nil?
      fields
    end

    # This one with the name +answer+ gives (an IdleClient::Summary's model);
    # itself when it gives none (a plain String).
    # @return [AnsweredModel]
    def answered_by(answer)
      named = self.class.of(answered: (answer.model if answer.respond_to?(:model)), configured: configured)
      named.id ? named : self
    end

    # For people: the id, else what is configured.
    def label = id || (configured ? "unknown (#{configured})" : "unknown")
  end
end
