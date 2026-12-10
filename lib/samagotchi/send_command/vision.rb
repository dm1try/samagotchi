# frozen_string_literal: true

require_relative "../config"
require_relative "../effective_model"
require_relative "../host_registry"
require_relative "../model_profile"
require_relative "../vision_support"

module Samagotchi
  # Only .continued_model needs it (a --continues link).
  autoload :SessionContinue, File.expand_path("../session_continue", __dir__)

  class SendCommand
    # Whether a session's model takes images, and the words a turn with
    # images is refused with: chi send's check, and every chi web route
    # that takes images asks the same helpers (they require only this file,
    # not all of chi send).
    module Vision
      # An answer that is neither yes nor no: the worker asks again when the
      # turn runs.
      UNKNOWN = VisionSupport::Answer.new(value: nil, reason: nil)

      # Whether +model_name+ (a session's; blank: the configured default)
      # takes images, decided as its worker decides before a turn with images
      # (Engine#turn_vision: VisionSupport, with models.<name>.vision under
      # the name as given (maybe an alias), the alias's target, the part
      # after a host prefix and the bare name). A native
      # host whose /props doesn't answer is unknown here, not a no: the
      # worker asks again when the turn runs.
      # @param typed [String, nil] the name the model was typed as (a session's model_typed)
      # @return [VisionSupport::Answer] value nil when unknown
      def self.answer(model_name, registry: nil, typed: nil)
        registry ||= HostRegistry.current
        name = ModelProfile.required_model_name(model_name)
        model = EffectiveModel.of(registry, ModelChoice.new(name: name, typed: typed.to_s.strip.empty? ? name : typed))
        return model.vision_support(nil) if model.chat?

        answer = model.vision_support(model.profile_resolution.profile)
        props = model.client.server_props(model: model.bare)
        return UNKNOWN if answer.no? && !props&.answered? && !configured_no?(answer)

        answer
      rescue StandardError
        UNKNOWN
      end

      # .refusal for +model_name+ (+typed+: as the user typed it) on
      # .answer's answer: every chi web route that takes images asks this
      # one helper.
      def self.refusal_for(model_name, typed: nil) = refusal(model_name, answer(model_name, typed: typed))

      # What to say when +answer+ (.answer's for +model_name+) is a
      # no, or nil: the words chi send and chi web's turn and create routes
      # refuse images with.
      def self.refusal(model_name, answer)
        return nil unless answer.no?

        name = model_name.to_s.strip
        name = Samagotchi::Config.get("default.model").to_s.strip if name.empty?
        name = "the model" if name.empty?
        "#{name} can't take images (#{answer.reason}); send text only or switch the model (/model)"
      end

      # The model a --continues link of +previous+ runs, for the images
      # check: +model+'s (blank: the previous link's, else the default it
      # falls back to; SessionContinue.model_for).
      # @return [Array(String, String)] [model_name, model_typed]
      # @raise [ModelProfile::MissingModel] a model it can't start on
      def self.continued_model(previous, model)
        choice = SessionContinue.model_for(previous, model)
        inherited = model.to_s.strip.empty? && choice.warning.nil?
        inherited ? [previous.model_name, previous.model_typed] : [choice.model, nil]
      end

      # A no from the config (models: / hosts: vision: false) holds without
      # the server.
      def self.configured_no?(answer) = answer.reason.to_s.include?("sets vision: false")
      private_class_method :configured_no?
    end
  end
end
