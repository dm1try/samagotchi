# frozen_string_literal: true

require_relative "privileges"
require_relative "roles"

module Samagotchi
  module Web
    # Who a chi web request is (App#principal_for): the owner or a
    # participant admitted by a grant. A route's action (App::ROUTES' fourth
    # column, a privilege's name) is checked against its role's privileges
    # (Web::Roles), and a turn's author comes from it, never from the
    # request body. See docs/internals/remote-sessions.md (Trust model).
    #
    # +kind+ :owner or :participant: the role it holds, and otherwise only
    # for words on screen and the grant (never an allow/deny decision);
    # +grant+ what admitted a participant (nil for the owner).
    Principal = Data.define(:kind, :grant) do
      def owner? = kind == :owner

      # What this principal holds: its role's privileges (Roles::OWNER every
      # registered one, Roles::PARTICIPANT a participant's), any other kind
      # nothing.
      def privileges = Roles.privileges(kind)

      # Whether this principal holds the privilege +name+ (the action a
      # ROUTES row performs, or a handler's any-or-own choice). An
      # unregistered name raises Privileges::Unknown.
      def permits?(name) = privileges.include?(Privileges.fetch(name).name)

      # The author a turn this principal sends carries: nil for the owner,
      # so an owner's turn, its input file and its session stay as they
      # were; any other principal's names it through its grant.
      def author = owner? ? nil : grant.author
    end

    Principal::OWNER = Principal.new(kind: :owner, grant: nil)
  end
end
