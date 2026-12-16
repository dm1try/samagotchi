# frozen_string_literal: true

require "json"
require "uri"

module Samagotchi
  class Bridge
    # Reading a request and writing the reply on a connection: the request line,
    # headers and body (MAX_BODY_BYTES), the target split, the JSON reply and
    # the body parse. Mixed into Bridge (#handle_connection, the parts' routes).
    module HttpIO
      private

      def read_request(io)
        request_line = io.gets
        return nil if request_line.nil? || request_line.empty?

        method, target, = request_line.split(" ")
        return nil if method.nil? || target.nil?

        headers = {}
        content_length = 0
        while (line = io.gets)
          break if ["\r\n", "\n"].include?(line)

          key, value = line.split(":", 2)
          next unless key

          headers[key.strip.downcase] = value.to_s.strip
          content_length = value.to_s.to_i if key.strip.downcase == "content-length"
        end

        # Nothing a client sends is this big (images travel as refs): the body
        # is skipped, not kept, so the client reads a 413 rather than a reset.
        too_large = content_length > MAX_BODY_BYTES
        skip_body(io, content_length) if too_large
        body = content_length > 0 && !too_large ? io.read(content_length) : nil
        path, query = split_target(target)
        { method: method, path: path, query: query, headers: headers, body: body, too_large: too_large }
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError
        nil
      end

      def skip_body(io, length)
        left = [length, 32 * MAX_BODY_BYTES].min
        while left.positive?
          chunk = io.read([left, 65_536].min)
          break if chunk.nil? || chunk.empty?

          left -= chunk.bytesize
        end
      end

      def split_target(target)
        query = nil
        path = target
        if target.include?("?")
          path, query = target.split("?", 2)
        end
        [URI.decode_www_form_component(path), query]
      rescue StandardError
        [target, nil]
      end

      def write_json(io, status, extra_headers, body)
        Thread.current[:bridge_status] = status
        extra_headers ||= {}
        body ||= {}
        data = JSON.generate(body)
        reason = HTTP_REASONS.fetch(status, "OK")
        headers = {
          "Content-Type" => "application/json",
          "Content-Length" => data.bytesize.to_s,
          "Connection" => "close",
          "Cache-Control" => "no-store"
        }.merge(extra_headers)

        io.write("HTTP/1.1 #{status} #{reason}\r\n")
        headers.each { |k, v| io.write("#{k}: #{v}\r\n") }
        io.write("\r\n")
        io.write(data) unless body.nil? || status == 204
        io.flush
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError
        nil
      end

      # Parse a JSON body defensively; returns nil on failure.
      def parse_json(body)
        return nil if body.nil? || body.strip.empty?

        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      def close_after_request?(headers)
        headers["connection"].to_s.downcase == "close"
      end

      HTTP_REASONS = {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Content Too Large",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        501 => "Not Implemented"
      }.freeze
    end
  end
end
