# frozen_string_literal: true

require "json"
require "samagotchi/grants"
require "samagotchi/participants"
require "samagotchi/session"

# A grant as an older chi issued it: role "reviewer" in grants.json and in
# its session's participants.json, with today's "pair" mode (the last such
# chi's) or without it (+mode+ nil: a read-only invite). This chi invites
# only role participant (Grants::ROLE): its gate answers token_outdated
# (Grants::Grant#state :outdated) and the worker refuses the turns
# ("revoked").
module OutdatedGrants
  # @param grants [Samagotchi::Grants]
  # @param grant [Samagotchi::Grants::Grant]
  # @return [Samagotchi::Grants::Grant] the grant as the store now reads it
  def make_outdated!(grants, grant, state_dir:, mode: "pair")
    older = ->(row) { row.merge!("role" => "reviewer", "mode" => mode).compact! if row["id"] == grant.id }
    store = JSON.parse(File.read(grants.path))
    store["grants"].each(&older)
    File.write(grants.path, JSON.generate(store))
    sidecar = File.join(Samagotchi::Session.session_dir(grant.session_id, state_dir: state_dir), Samagotchi::Participants::FILE)
    if File.exist?(sidecar)
      data = JSON.parse(File.read(sidecar))
      data["participants"].each(&older)
      File.write(sidecar, JSON.generate(data))
    end
    grants.find(grant.id)
  end
end
