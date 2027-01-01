# frozen_string_literal: true

require "zlib"

module Samagotchi
  module Web
    # gzip for chi web's text answers (JSON, JS, CSS, HTML), when the client
    # takes it: App#call passes each answer through, so no route does it
    # itself. A phone or a remote machine gets a long session in a fraction
    # of the bytes.
    #
    # Left as they are: an event stream (a hijacked or enumerable body, never
    # a whole one), images, an answer already encoded, anything under
    # MIN_BYTES, and every answer to a POST or DELETE: those are small, and
    # the ones that carry a new token or link are among them. Which GETs stay
    # out for what they hold is App#compressed's. Why this is safe:
    # docs/internals/web-frontend.md (Compressed answers).
    module Compression
      # A smaller one fits in a few packets anyway.
      MIN_BYTES = 4096
      # The fastest level: about 10 ms for a 1.6 MB answer, where level 6
      # takes four times as long for a fifth less (measured on an M5). Cheap
      # enough for loopback, which can't be left out: a tunnel or a proxy on
      # this machine comes from there too. Nothing is kept: a file of the page
      # takes well under 1 ms, and a reload's are 304s.
      LEVEL = Zlib::BEST_SPEED
      TYPES = %w[application/json application/javascript text/javascript text/css text/html application/manifest+json].freeze

      module_function

      # @param env [Hash] the request's Rack env
      # @param response [Array] [status, headers, body]
      # @return [Array] the response, its body gzipped when it may be. Vary is
      #   on every answer another Accept-Encoding would change (its 304 too).
      def call(env, response)
        status, headers, body = response
        return response unless %w[GET HEAD].include?(env["REQUEST_METHOD"])
        return [status, vary(headers), body] if status == 304
        return response unless status == 200 && whole_text?(headers, body)
        return [status, vary(headers), body] unless accepted?(env["HTTP_ACCEPT_ENCODING"])

        zipped = Zlib.gzip(body.join, level: LEVEL)
        [status, vary(headers).merge("Content-Encoding" => "gzip", "Content-Length" => zipped.bytesize.to_s), [zipped]]
      end

      def whole_text?(headers, body)
        body.is_a?(Array) && !headers.key?("rack.hijack") && !headers.key?("Content-Encoding") &&
          TYPES.include?(headers["Content-Type"].to_s.split(";").first) && body.sum(&:bytesize) >= MIN_BYTES
      end

      def vary(headers) = headers.merge("Vary" => "Accept-Encoding")

      # Whether an Accept-Encoding header takes gzip: named, or by "*", and
      # not with q=0.
      def accepted?(header)
        codings = header.to_s.downcase.split(",").to_h do |part|
          name, *params = part.split(";").map(&:strip)
          [name, params.none? { |param| param.match?(/\Aq=0(?:\.0*)?\z/) }]
        end
        codings.fetch("gzip") { codings.fetch("*", false) }
      end

      private_class_method :whole_text?, :vary
    end
  end
end
