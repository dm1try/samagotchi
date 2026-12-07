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
    # The audience a non-owner reads from the session's worker
    # (docs/internals/audiences.md): its +name+ (the Bridge's route segment)
    # and +viewer+ (the grant's id). chi web builds every audience request
    # from it, never from the page's query.
    AudienceRef = Data.define(:name, :viewer) do
      # The audience each grant role reads (its name a Roles::BY_NAME key).
      const_set(:BY_ROLE, { "participant" => "participant" }.freeze)

      # The ref for +grant+, nil when its role names no audience.
      def self.for(grant)
        name = grant && AudienceRef::BY_ROLE[grant.role.to_s]
        name && new(name: name, viewer: grant.id.to_s)
      end
    end

    Principal = Data.define(:kind, :grant) do
      def owner? = kind == :owner

      # What this principal holds: its role's privileges (Roles::OWNER every
      # registered one, Roles::PARTICIPANT a participant's), any other kind
      # nothing.
      def privileges = Roles.privileges(kind)

      # Whether this principal holds the privilege +name+ (the action a
      # ROUTES row performs, a handler's any-or-own choice, or a bundle
      # privilege — a dotted `<bundle>.<action>` name, held by the owner
      # always and by another role only what Roles::BUNDLE lists it): the one
      # check is Roles.holds?. An unregistered core name raises
      # Privileges::Unknown; a dotted name never does.
      def permits?(name) = Roles.holds?(kind, name)

      # The author a turn this principal sends carries: nil for the owner,
      # so an owner's turn, its input file and its session stay as they
      # were; any other principal's names it through its grant.
      def author = owner? ? nil : grant.author

      # What this principal reads of a session's live view: nil for the
      # owner (the session's own stream and snapshot), else its grant's
      # AudienceRef (nil for a grant whose role names no audience: refused).
      def audience = owner? ? nil : AudienceRef.for(grant)
    end

    Principal::OWNER = Principal.new(kind: :owner, grant: nil)
  end
end
