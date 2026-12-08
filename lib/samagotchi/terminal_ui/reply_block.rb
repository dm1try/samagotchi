# frozen_string_literal: true

require "shellwords"
require_relative "../web/qr"

module Samagotchi
  class TerminalUI
    # A private command's reply (Plugin::Reply's wire, docs/plugins.md,
    # Commands) printed as a card is: framed, in the reply's one order
    # (body, rows, folded groups, warning, secret, then the other actions),
    # each action as the line to type (`→ /x cap p_ab12cd DOLLARS`: an
    # asked field by its name in capitals), the secret whole on its own line
    # with no rail, and its QR code on a terminal. Mixed into Formatting
    # (paint, wrap_plain, strip_markdown, card_url_lines, card_width).
    module ReplyBlock
      DOT = { "on" => ["●", 32], "off" => ["○", 90] }.freeze

      # @param reply [Hash] the wire (String or Symbol keys)
      # @param name [String] the command's name: the head when the reply has
      #   no title
      # @param params_for [#call] a command's name → its Commands::Params
      #   (nil when unknown): an action's line follows its declared order
      # @param qr [Boolean] print the secret's QR code (a terminal)
      # @return [String]
      def reply_block(reply, name: "", params_for: ->(_name) {}, qr: false, width: nil)
        reply = reply_keys(reply)
        width = [(width || card_width).to_i, 24].max
        rail = paint("│", 90)
        lines = [paint("┌ #{screen_text(reply[:title] || name)}", 1)]
        text = lambda do |body|
          wrap_plain(strip_markdown(screen_text(body, lines: true)), width - 2).map { |line| line.empty? ? rail : "#{rail} #{line}" }
        end
        lines.concat(text.call(reply[:body]))
        actions = Array(reply[:actions])
        rows = Array(reply[:rows]).each_with_index.to_a
        rows.reject { |row, _| row[:group] }.each { |row, i| lines.concat(reply_row_lines(row, i, actions, rail, params_for)) }
        rows.select { |row, _| row[:group] }.group_by { |row, _| row[:group] }.each do |group, members|
          lines << "#{rail} #{paint("#{group} (#{members.size})", 90)}"
          members.each { |row, i| lines.concat(reply_row_lines(row, i, actions, rail, params_for, indent: "  ")) }
        end
        lines.concat(text.call(reply[:warn]).map { |line| line.sub(rail, paint("│", 33)) }) if reply[:warn]
        lines.concat(reply_secret_lines(reply[:secret], rail, qr)) if reply[:secret]
        own = actions.reject { |action| action[:row] }
        (own.select { |a| a[:open] } + own.reject { |a| a[:open] }).each { |a| lines.concat(reply_action_lines(a, rail, params_for)) }
        lines << paint("└", 90)
        lines.join("\n")
      end

      # #reply_block, or, should drawing fail, the secret's text alone: the
      # one-time value is never lost (the attached TUI and the one-shot).
      # @return [String]
      def reply_block_or_secret(reply, **)
        reply_block(reply, **)
      rescue StandardError # degrade-ok: the reply's words are the bundle's; its secret is still printed
        text = reply_keys(reply).dig(:secret, :text) if reply.is_a?(Hash)
        text ? "could not draw the reply; its value, shown once:\n#{screen_text(text)}" : "could not draw the reply"
      end

      # The line to type for +action+: its command, then its values and asked
      # fields in the command's declared order, as words while they follow
      # it (a rest: true field last of them), else as --name value; an
      # asked field by its name in capitals. A plain line as it is.
      # @return [String]
      def reply_action_command(action, params_for)
        action = reply_keys(action)
        values = (action[:values] || {}).transform_keys(&:to_s)
        asked = Array(action[:ask]).map { |field| field[:name].to_s }
        return action[:command].to_s if values.empty? && asked.empty?

        word = ->(name) { asked.include?(name) ? name.upcase : Shellwords.escape(values[name].to_s) }
        given = values.keys | asked
        declared = params_for.call(action[:command].to_s)&.fields || []
        words = []
        declared.each do |field|
          break unless given.include?(field.name)

          words << word.call(given.delete(field.name))
          break if field.rest
        end
        options = given.map { |name| "--#{name} #{word.call(name)}" }
        ([action[:command]] + words + options).join(" ")
      end

      private

      # A bundle's text as a terminal prints it: control characters (an
      # escape sequence) out, new lines kept with +lines+.
      def screen_text(text, lines: false)
        text.to_s.gsub(lines ? /[[:cntrl:]&&[^\n]]/ : /[[:cntrl:]]/, " ")
      end

      def reply_keys(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_sym, reply_keys(item)] }
        when Array then value.map { |item| reply_keys(item) }
        else value
        end
      end

      def reply_row_lines(row, index, actions, rail, params_for, indent: "")
        mark, color = DOT[row[:dot]]
        title = [row[:title], row[:note]].map(&:to_s).reject(&:empty?).join(" · ")
        sub = row[:sub].to_s
        sub = paint(sub, 33) if row[:state] == "warn" && !sub.empty?
        sub = paint(sub, 31) if row[:state] == "error" && !sub.empty?
        line = "#{rail} #{indent}#{"#{paint(mark, color)} " if mark}#{[title, sub].reject(&:empty?).join(" · ")}"
        [line] + actions.select { |action| action[:row] == index }
                        .flat_map { |action| reply_action_lines(action, rail, params_for, indent: "#{indent}  ") }
      end

      def reply_action_lines(action, rail, params_for, indent: "")
        return card_url_lines(action, rail) if action[:url]

        command = screen_text(reply_action_command(action, params_for))
        label = screen_text(action[:label])
        line = "#{rail} #{indent}#{paint("→ #{command}", action[:confirm] ? 31 : 36)}"
        line += paint("  #{label}", 90) unless label.empty? || label == command
        [line]
      end

      # The secret whole, alone on its line (no rail, no paint, no wrap: a
      # copy or a terminal's click gets all of it), its label before it, its
      # note after, its QR code on a terminal.
      def reply_secret_lines(secret, rail, qr)
        lines = ["#{rail} #{paint(secret[:label] || "Shown once", 1)}:", secret[:text].to_s]
        lines.concat(Web::QR.try_lines(secret[:text].to_s)) if qr && secret[:qr]
        lines << "#{rail} #{secret[:note]}" if secret[:note]
        lines
      end
    end
  end
end
