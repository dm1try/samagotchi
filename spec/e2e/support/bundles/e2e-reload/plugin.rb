# frozen_string_literal: true

# The e2e suite's reload bundle: installed --dev from a copy of this folder,
# whose plugin.rb the reload scenario rewrites before /reload e2e-reload.
class Plugin
  def register(chi)
    chi.command("/e2e-reload", "the reload bundle's first command") { |_args, _ctx| "e2e-reload v1" }
  end
end
