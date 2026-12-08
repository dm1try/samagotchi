# frozen_string_literal: true

module Samagotchi
  # Where the asker of a private command reaches chi web, for a link the
  # command builds (a link builder's public_url: and base:; its first caller
  # is ctx.grants, phase 2a). chi web sets it when it relays a held POST /command,
  # from what it started with (its public URL and identity header) and where
  # the request reached it (the link base chi web gives an invite), never
  # from the page's body. A terminal's ask carries none: .current then gives
  # this machine's, as chi share has it (SessionAccess::Local#asker_link:
  # the config's or a running tunnel's public URL, and a probe of the local
  # chi web called only when a link needs it).
  #
  # @!attribute public_url [Web::PublicUrl, nil]
  # @!attribute base [String, #call, nil] "http://192.168.1.5:4567/", or a
  #   callable that gives it (called only when there is no public URL)
  # @!attribute facts [Hash{String=>Object}] chi web's web: hash whole
  #   (origin, identity_header, base, lan: the invite route's lan); its keys
  #   are the link builder's business ({} for this machine's)
  AskerLink = Data.define(:public_url, :base, :facts) do
    def initialize(public_url: nil, base: nil, facts: {}) = super

    # What chi web sends the Bridge as a held command's web: ({origin:,
    # identity_header:, base:, lan:}: null for none).
    def to_wire
      { origin: public_url&.origin, identity_header: public_url&.identity_header,
        base: (base unless base.respond_to?(:call)), lan: facts["lan"] }
    end

    # Its base, a callable's answer when it is one.
    def base_url = base.respond_to?(:call) ? base.call : base

    # A link's inputs are no secret, but stay out of a log line all the same.
    def inspect = "#<AskerLink>"
    alias_method :to_s, :inspect
  end

  class AskerLink
    KEY = :samagotchi_asker_link

    # chi web's web: hash, kept whole on the held command (.facts): read
    # in the run; nil for none or a bad one.
    # @return [AskerLink, nil]
    def self.from_wire(hash)
      return nil unless hash.is_a?(Hash)

      # Here, not at the top: a worker loads no chi web file until a held
      # command from chi web runs (spec/core_without_web_spec.rb).
      require_relative "web/public_url"
      hash = hash.transform_keys(&:to_s).freeze
      base = hash["base"].is_a?(String) && hash["base"].match?(%r{\Ahttps?://}) ? hash["base"] : nil
      public_url = begin
        Web::PublicUrl.from_config(url: hash["origin"], identity_header: hash["identity_header"])
      rescue Web::PublicUrl::Invalid
        nil
      end
      return nil if public_url.nil? && base.nil?

      new(public_url: public_url, base: base, facts: hash)
    end

    # This machine's (chi share's, a terminal's ask): +public_url+ (the
    # config's or a running tunnel's), else its local chi web, +probe+d
    # only when a link needs it (yielded the web it found: ip, port).
    # @param probe [#call] gives the local chi web ({ip:, port:})
    # @return [AskerLink]
    def self.this_machine(public_url, probe)
      base = lambda do
        web = probe.call
        yield web if block_given?
        "http://#{web.ip || "127.0.0.1"}:#{web.port}/"
      end
      new(public_url: public_url, base: base)
    end

    # Run the block as +asker+'s command (the private run's thread).
    def self.as(asker)
      outer = Thread.current[KEY]
      Thread.current[KEY] = asker
      yield
    ensure
      Thread.current[KEY] = outer
    end

    # The running private command's asker: chi web's, or else this
    # machine's (+fallback+, built only when asked).
    # @param fallback [#call] gives an AskerLink
    # @return [AskerLink, nil]
    def self.current(fallback: nil) = Thread.current[KEY] || fallback&.call
  end
end
