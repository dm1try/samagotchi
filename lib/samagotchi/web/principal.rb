# frozen_string_literal: true

require_relative "privileges"

module Samagotchi
  module Web
    # Who a chi web request is (App#principal_for): the owner or a
    # participant admitted by a grant. The routes' permission column
    # (App::ROUTES, a privilege's name) is checked against its privileges
    # (Web::Privileges), and a turn's author comes from it, never from the
    # request body. See docs/internals/remote-sessions.md (Trust model).
    #
    # +kind+ :owner or :participant; +grant+ what admitted a participant
    # (nil for the owner).
    Principal = Data.define(:kind, :grant) do
      def owner? = kind == :owner

      # What this principal holds: the owner every registered privilege, a
      # participant Privileges::PARTICIPANT, any other kind nothing.
      def privileges
        return Privileges::OWNER if owner?

        kind == :participant ? Privileges::PARTICIPANT : Privileges::NONE
      end

      # Whether this principal holds the privilege +name+ (a ROUTES row's
      # permission): the owner's every route, a participant's only the
      # :participant ones. An unregistered name raises Privileges::Unknown.
      def permits?(name) = privileges.include?(Privileges.fetch(name).name)

      # The author a turn this principal sends carries: nil for the owner,
      # so an owner's turn, its input file and its session stay as they
      # were; any other principal's names it through its grant.
      def author = owner? ? nil : grant.author
    end

    Principal::OWNER = Principal.new(kind: :owner, grant: nil)
  end
end
