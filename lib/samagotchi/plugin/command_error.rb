# frozen_string_literal: true

module Samagotchi
  module Plugin
    # A command's clean error (docs/plugins.md, Commands): raised in a
    # chi.command block, it is the command's error answer in its own words,
    # "/share: <message>" with no class name, and +field+ names the field
    # it is about (a page outlines it; the held answer's field:). Any other
    # raise is shown as "/share: <class>: <message>". Core's own check of a
    # params: command's values answers the same way.
    class CommandError < StandardError
      attr_reader :field

      # @param field [String, Symbol, nil] one of the command's params
      def initialize(message = nil, field: nil)
        @field = field&.to_s
        super(message)
      end
    end
  end
end
