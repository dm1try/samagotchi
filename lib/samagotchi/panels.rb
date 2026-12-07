# frozen_string_literal: true

require_relative "plugin/chips"

module Samagotchi
  # A bundle's declared panels (the manifest's panels:, docs/plugins.md,
  # Panels): what chi web's session bar and a participant's bar show of a
  # bundle, as data chi web serves with no plugin loaded
  # (Web::PluginPanelRows). Experimental.
  #
  #   panels:
  #     - name: share
  #       slot: session_bar        # the owner's info bar (phone: the ⋯ menu)
  #       label: participants      # the chip's words when no block lends it
  #       title: Participants
  #       blocks: [participants]   # core's who-block: today's share panel body
  #     - name: rules
  #       slot: participant_bar
  #       visible_to: participants.view
  #       blocks:
  #         - text: chi acts under the owner's rules
  #
  # Who sees a panel is a privilege check (.visible), never a role's name:
  # visible_to: names one bundle privilege (`<this bundle>.<action>`,
  # Web::Roles::BUNDLE_NAME); without one only the owner sees it.
  module Panels
    # A block: +kind+ :text (+text+ the words: markdown on the session bar,
    # one plain line on the participant's) or :participants (core's
    # who-block, +text+ nil).
    Block = Data.define(:kind, :text) do
      def participants? = kind == :participants

      def to_h = participants? ? PARTICIPANTS : { "text" => text }
    end

    # A panel as the manifest declares it (+label+, +title+, +visible_to+
    # nil when not given).
    Panel = Data.define(:name, :slot, :label, :title, :visible_to, :blocks) do
      def to_h
        { "name" => name, "slot" => slot, "label" => label, "title" => title, "visible_to" => visible_to,
          "blocks" => blocks.map(&:to_h) }.compact
      end
    end

    class Invalid < ArgumentError; end

    SLOTS = %w[session_bar participant_bar].freeze
    KEYS = %w[name slot label title visible_to blocks].freeze
    # The who-block's name in blocks:.
    PARTICIPANTS = "participants"
    MAX_PANELS = 3
    MAX_BLOCKS = 6
    MAX_LABEL = Plugin::Chips::MAX_LABEL
    MAX_TITLE = Plugin::Chips::MAX_TITLE
    MAX_TEXT = Plugin::Chips::MAX_BODY
    # A participant's bar holds one short plain line.
    MAX_BAR_TEXT = 80
    # The privilege a panel without visible_to asks for: a bundle
    # privilege's shape that no role but the owner holds (Web::Roles::BUNDLE
    # never lists it), so it is never a raise and fails closed.
    OWNER_ONLY = "chi.owner_only"
    # Core's who-block lists, caps and revokes participants: it is drawn
    # only for whoever holds the privilege its routes need.
    WHO_BLOCK_PRIVILEGE = "participants_admin"

    module_function

    # The manifest's panels: list, for bundle +bundle+ (its visible_to must
    # name this bundle's own privilege).
    # @return [Array<Panel>] [] when absent
    # @raise [Invalid]
    def parse_list(raw, bundle:)
      return [] if raw.nil?
      raise Invalid, "panels: must be a list of mappings" unless raw.is_a?(Array)
      raise Invalid, "panels: lists #{raw.size} panels, at most #{MAX_PANELS}" if raw.size > MAX_PANELS

      panels = raw.map { |item| parse(item, bundle: bundle) }
      twice = panels.map(&:name).tally.select { |_name, count| count > 1 }.keys
      raise Invalid, "panels: #{twice.join(", ")} listed more than once" unless twice.empty?

      panels
    end

    # @raise [Invalid]
    def parse(item, bundle:)
      raise Invalid, "panels: each item must be a mapping, not #{item.inspect}" unless item.is_a?(Hash)

      data = item.transform_keys(&:to_s)
      name = data["name"]
      raise Invalid, "panels: name #{name.inspect} isn't a panel name (lowercase letters, digits and -, at most 40)" unless name.is_a?(String) && name.match?(Plugin::Chips::NAME)

      unknown = data.keys - KEYS
      raise Invalid, "panels: #{name}: unknown key #{unknown.join(", ")} (#{KEYS.join(", ")})" unless unknown.empty?

      slot = data["slot"]
      raise Invalid, "panels: #{name}: slot must be #{SLOTS.join(" or ")}, not #{slot.inspect}" unless SLOTS.include?(slot)

      label = line(data["label"], "#{name}: label", MAX_LABEL)
      title = line(data["title"], "#{name}: title", MAX_TITLE)
      visible_to = privilege_of(data["visible_to"], name, bundle)
      blocks = blocks(data["blocks"], name, slot)
      check_slot(name, slot, label, visible_to, blocks)
      Panel.new(name: name, slot: slot, label: label, title: title, visible_to: visible_to, blocks: blocks.freeze)
    end

    # The panels +holds+ (a principal's permits?: a privilege's name →
    # true or false) may see: a panel whose visible_to it holds (no
    # visible_to: OWNER_ONLY), with the who-block left out unless it holds
    # WHO_BLOCK_PRIVILEGE; a panel left with no block is left out too.
    # @return [Array<Panel>]
    def visible(panels, holds:)
      panels.filter_map do |panel|
        next unless holds.call(panel.visible_to || OWNER_ONLY)

        blocks = panel.blocks.reject { |block| block.participants? && !holds.call(WHO_BLOCK_PRIVILEGE) }
        panel.with(blocks: blocks) unless blocks.empty?
      end
    end

    # One line of at most +max+ characters, nil when absent.
    def line(raw, what, max)
      return nil if raw.nil?

      unless raw.is_a?(String) && !raw.strip.empty? && raw.length <= max && !raw.match?(/[[:cntrl:]]/)
        raise Invalid, "panels: #{what} must be one line of at most #{max} characters, not #{raw.inspect}"
      end

      raw.strip
    end

    def privilege_of(raw, name, bundle)
      return nil if raw.nil?

      require_relative "web/roles"
      own = "#{bundle}."
      return raw if raw.is_a?(String) && raw.start_with?(own) && raw.match?(Web::Roles::BUNDLE_NAME)

      unless "#{own}x".match?(Web::Roles::BUNDLE_NAME)
        raise Invalid, "panels: #{name}: visible_to #{raw.inspect}: the bundle #{bundle} can name no privilege " \
                       "(a privilege's bundle part is lowercase letters, digits and -)"
      end
      raise Invalid, "panels: #{name}: visible_to must be #{bundle}.<action> (this bundle's own; the action a " \
                     "lowercase word, at most 32), not #{raw.inspect}"
    end

    def blocks(raw, name, slot)
      unless raw.is_a?(Array) && !raw.empty? && raw.size <= MAX_BLOCKS
        raise Invalid, "panels: #{name}: blocks must be a list of 1 to #{MAX_BLOCKS} blocks"
      end

      blocks = raw.map { |item| block(item, name) }
      who = blocks.count(&:participants?)
      raise Invalid, "panels: #{name}: the participants block comes at most once" if who > 1
      raise Invalid, "panels: #{name}: the participants block is a session_bar block" if who.positive? && slot != "session_bar"

      blocks
    end

    def block(item, name)
      return Block.new(kind: :participants, text: nil) if item == PARTICIPANTS

      text = item.is_a?(Hash) && item.size == 1 ? item.transform_keys(&:to_s)["text"] : nil
      unless text.is_a?(String) && !text.strip.empty? && text.length <= MAX_TEXT
        raise Invalid, "panels: #{name}: a block is participants or {text: markdown of at most #{MAX_TEXT} " \
                       "characters}, not #{item.inspect}"
      end

      Block.new(kind: :text, text: text)
    end

    # A session_bar chip needs words: a who-block lends core's, else the
    # label. A participant's bar is one plain line a privilege lets them see.
    def check_slot(name, slot, label, visible_to, blocks)
      if slot == "session_bar"
        raise Invalid, "panels: #{name}: a session_bar panel without the participants block needs a label" if label.nil? && blocks.none?(&:participants?)

        return
      end

      raise Invalid, "panels: #{name}: a participant_bar panel needs visible_to (else no one sees it)" if visible_to.nil?

      text = blocks.first.text
      return if blocks.size == 1 && text.length <= MAX_BAR_TEXT && !text.match?(/[[:cntrl:]]/)

      raise Invalid, "panels: #{name}: a participant_bar panel is one text block of one line, at most #{MAX_BAR_TEXT} characters"
    end
    private_class_method :line, :privilege_of, :blocks, :block, :check_slot
  end
end
