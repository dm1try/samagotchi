# frozen_string_literal: true

require_relative "answered_model"
require_relative "model_ref"

module Samagotchi
  # The model value `served`: "whatever this host serves now" (main:served;
  # a bare `served` is the default host's). ModelRef stays pure, so `served`
  # is just an id there; callers ask this module whether a ref is one.
  # ServedLookup resolves it from the host's own /v1/models (the one id it
  # lists), never from hosts.<name>.models. The word is reserved (any case):
  # an alias named `served` is ignored (ConfigFile.model_aliases).
  module ServedRef
    WORD = "served"

    module_function

    # Whether +ref+ (a ModelRef) is a served ref: its id, the alias applied,
    # is `served` in any case.
    def served?(ref) = !ref.nil? && word?(ref.id)

    # Whether +name+ is the word itself.
    def word?(name) = name.to_s.strip.casecmp?(WORD)

    # Whether +ref+, a stored ref (ModelRef#ref: its alias applied, "host:id"
    # when it names a host), is a served one: `served` or `<host>:served`.
    # No hosts needed: what the UIs ask of a session's model_name.
    # (AnsweredModel holds the pattern: no record names a model by it.)
    def stored?(ref) = AnsweredModel.moving?(ref)

    # Whether +name+ is written as a served ref (`served`, `main:served`)
    # before any alias: what HostRegistry#lookup_names leaves out (an alias
    # of main:served stays: a models: entry keyed by it applies).
    # @param hosts [Hash] configured hosts by name
    def literal?(name, hosts:)
      _, id = ModelRef.split(name, hosts: hosts)
      word?(id)
    end
  end
end
