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
  #       label: participants      # the chip's words while the session isn't running
  #       title: Participants
  #       view: /participants      # the panel shows this private command's answer
  #     - name: rules
  #       slot: participant_bar
  #       visible_to: participants.view
  #       blocks:
  #         - text: chi acts under the owner's rules
  #
  # A session_bar panel has blocks: (words) or view: (a private command of
  # the same bundle, asked as the panel opens; the chip's words are the
  # bundle's, ctx.panels). The participants block of an older manifest is
  # still read, for one release, and drawn nowhere: an installed bundle of
  # the last release keeps its other panels (Web::PluginPanelRows leaves
  # its panel out; chi bundle check warns on it).
  #
  # Who sees a panel is a privilege check (.visible), never a role's name:
  # visible_to: names one bundle privilege (`<this bundle>.<action>`,
  # Web::Roles::BUNDLE_NAME); without one only the owner sees it. A view:
  # panel is the owner's only.
  module Panels
    # A block: +kind+ :text (+text+ the words: markdown on the session bar,
    # one plain line on the participant's) or :participants (an older
    # manifest's block, read and drawn nowhere; +text+ nil).
    Block = Data.define(:kind, :text) do
      def participants? = kind == :participants

      def to_h = participants? ? PARTICIPANTS : { "text" => text }
    end

    # A panel as the manifest declares it (+label+, +title+, +visible_to+,
    # +view+ nil when not given; +blocks+ [] for a view: panel).
    Panel = Data.define(:name, :slot, :label, :title, :visible_to, :blocks, :view) do
      def initialize(name:, slot:, label:, title:, visible_to:, blocks:, view: nil)
        super
      end

      def to_h
        { "name" => name, "slot" => slot, "label" => label, "title" => title, "visible_to" => visible_to,
          "view" => view, "blocks" => (blocks.map(&:to_h) unless view) }.compact
      end

      # An older manifest's participants block: the panel is drawn nowhere.
      def old_block? = blocks.any?(&:participants?)
    end

    class Invalid < ArgumentError; end

    SLOTS = %w[session_bar participant_bar].freeze
    KEYS = %w[name slot label title visible_to blocks view].freeze
    # An older manifest's block (read for one release, drawn nowhere).
    PARTICIPANTS = "participants"
    OLD_BLOCK = PARTICIPANTS
    # A view: is a command's name (Plugin::Api::COMMAND_NAME's rule).
    VIEW = %r{\A/[a-z][a-z0-9_-]{0,31}\z}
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
      return view_panel(data, name, slot, label, title, visible_to) if data.key?("view")

      blocks = blocks(data["blocks"], name, slot)
      check_slot(name, slot, label, visible_to, blocks)
      Panel.new(name: name, slot: slot, label: label, title: title, visible_to: visible_to, blocks: blocks.freeze)
    end

    # A view: panel: a session_bar one with a label, no blocks, no
    # visible_to (a participant can run no command).
    def view_panel(data, name, slot, label, title, visible_to)
      view = data["view"]
      raise Invalid, "panels: #{name}: blocks or view, not both" if data.key?("blocks")
      raise Invalid, "panels: #{name}: view must be a command's name (/name), not #{view.inspect}" unless view.is_a?(String) && view.match?(VIEW)
      raise Invalid, "panels: #{name}: a view panel is a session_bar panel" unless slot == "session_bar"
      raise Invalid, "panels: #{name}: a view panel needs a label (the chip's words while the session isn't running)" if label.nil?
      raise Invalid, "panels: #{name}: a view panel is the owner's: no visible_to" if visible_to

      Panel.new(name: name, slot: slot, label: label, title: title, visible_to: nil, blocks: [].freeze, view: view)
    end

    # The panels +holds+ (a principal's permits?: a privilege's name →
    # true or false) may see: a panel whose visible_to it holds (no
    # visible_to: OWNER_ONLY).
    # @return [Array<Panel>]
    def visible(panels, holds:)
      panels.select { |panel| holds.call(panel.visible_to || OWNER_ONLY) }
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
        raise Invalid, "panels: #{name}: blocks must be a list of 1 to #{MAX_BLOCKS} blocks (or the panel a view: command)"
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

    # A session_bar chip needs words: its label (an older manifest's
    # participants block had core's). A participant's bar is one plain line a
    # privilege lets them see.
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
    private_class_method :line, :privilege_of, :view_panel, :blocks, :block, :check_slot
  end
end
