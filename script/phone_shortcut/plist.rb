# frozen_string_literal: true

module PhoneShortcut
  # Writes an XML property list: hashes, arrays, strings, integers, booleans.
  module Plist
    HEAD = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
    XML
    ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;" }.freeze

    module_function

    def dump(value) = "#{HEAD}#{node(value)}</plist>\n"

    def node(value)
      case value
      when Hash then "<dict>\n#{value.map { |key, inner| "<key>#{escape(key)}</key>\n#{node(inner)}" }.join}</dict>\n"
      when Array then "<array>\n#{value.map { |inner| node(inner) }.join}</array>\n"
      when String then "<string>#{escape(value)}</string>\n"
      when Integer then "<integer>#{value}</integer>\n"
      when true, false then "<#{value}/>\n"
      else raise ArgumentError, "no property list form for #{value.class}"
      end
    end

    def escape(text) = text.gsub(/[&<>]/, ESCAPES)
  end
end
