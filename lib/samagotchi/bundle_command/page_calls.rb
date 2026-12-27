# frozen_string_literal: true

require_relative "../pages/runner"
require_relative "api_calls"

module Samagotchi
  class BundleCommand
    # What a page script's source calls of the page API (docs/pages.md), as
    # ApiCalls reads a plugin's: the classes behind `page`, `param`, `ui` and
    # `runtime` are the source of truth. It follows a call written on one of
    # them, the `ui` of a `page … do |ui|`, and a local that can only be one
    # (`list = runtime.sessions`). It doesn't follow a row inside a block
    # (`list.sessions.each { |s| s.nope }`) or a value handed to a method of
    # the script: a miss, never a false alarm.
    class PageCalls < ApiCalls
      ROOT = "Pages::Runner::Collector"
      # The words a script calls with nothing before them.
      WORDS = %i[page param runtime].freeze
      # What each page object's member gives, by its class: the only list of
      # page objects here. A new read of `runtime` is one entry, and one for
      # each class it returns. Three kinds of key:
      # - name: what the call returns: followed in a script;
      # - "name[]": a row of the list the call returns;
      # - "name{}": what the call's block gets as its first argument
      #   (`runtime.name do |x|`): followed in a script.
      # The rows are here for the checked-in list of the API
      # (spec/support/api_surface.rb), which promises their members too.
      # A class's file is its first name's: SessionStats::Listing is loaded
      # from session_stats.rb (.class_named).
      MEMBERS = {
        ROOT => { "page{}": "Pages::Builder", runtime: "Pages::Runtime" },
        "Pages::Runtime" => { schedules: "Pages::Runtime::ScheduleList", sessions: "SessionStats::Listing",
                              turn_excerpts: "TurnExcerpts::Result", follow_ups: "FollowUps::Result",
                              guard_blocks: "GuardBlocks::Result",
                              turns: "SavedTurns::Result", "turns{}": "SavedTurns::Session" },
        "Pages::Runtime::ScheduleList" => { "entries[]": "Pages::Runtime::Schedule" },
        "Pages::Runtime::Schedule" => { "history[]": "Pages::Runtime::Run" },
        "SessionStats::Listing" => { project: "SessionStats::Project", "projects[]": "SessionStats::Project",
                                     "sessions[]": "SessionStats::SessionCounts" },
        "SessionStats::SessionCounts" => { "turns[]": "SessionStats::TurnCounts" },
        "TurnExcerpts::Result" => { "excerpts[]": "TurnExcerpts::Excerpt" },
        "TurnExcerpts::Excerpt" => { "calls[]": "TurnExcerpts::Call" },
        "FollowUps::Result" => { "pairs[]": "FollowUps::Pair", left_out: "FollowUps::LeftOut", project: "SessionStats::Project" },
        "GuardBlocks::Result" => { "blocks[]": "GuardBlocks::Block", project: "SessionStats::Project" },
        "SavedTurns::Result" => { project: "SessionStats::Project" },
        "SavedTurns::Session" => { "turns[]": "SavedTurns::Turn" },
        "SavedTurns::Turn" => { "calls[]": "SavedTurns::Call" }
      }.freeze

      # A page object: how it is reached ("page.runtime.sessions", as
      # Plugin::Api::SINCE and the API's list name it) and its class.
      Place = Data.define(:path, :owner) do
        # @param key [Symbol] a key of MEMBERS
        # @return [Place, nil] what the member gives, nil when that is no page object
        def member(key)
          found = MEMBERS.dig(owner, key) or return nil
          # The builder goes by the name every script gives it.
          Place.new(path: key == :"page{}" ? "page.ui" : "#{path}.#{key}", owner: found)
        end

        # @return [Array<Place>] this one and everything behind it
        def all = [self, *MEMBERS.fetch(owner, {}).keys.flat_map { |key| member(key).all }]
      end
      # The reads of `runtime` that give text of the user's sessions: always
      # (nil), or when this keyword isn't the literal false.
      TEXT_READS = { turns: "include_text", guard_blocks: "include_text", follow_ups: nil, turn_excerpts: nil }.freeze
      START = Place.new(path: "page", owner: ROOT)

      # The class MEMBERS calls +name+, its file loaded.
      def self.class_named(name)
        require_relative "../#{name[/\A\w+/].gsub(/(?<=[a-z])(?=[A-Z])/, "_").downcase}"
        Samagotchi.const_get(name)
      end

      def initialize(source)
        super
        @variables = {} # a local's read => [the scope that has it, its name]
        @setters = Hash.new { |hash, key| hash[key] = [] } # [scope, name] => what sets it: writes, parameters
        @yielding = {} # a block's first parameter => the call the block is of
        read_locals if @nodes.any?
        @own = @nodes.grep(Prism::DefNode).map(&:name)
      end

      # Each call the script makes of the page API, with one "(keyword:)" more
      # for each keyword, by its place: "page.runtime.sessions(days:)". Not
      # one it guards with respond_to?. Nothing when it doesn't parse.
      # @return [Array<String>]
      def names
        calls.flat_map do |node|
          at = place_called(node)
          next [] if at.nil? || guarded?(node.name)

          name = "#{at.path}.#{node.name}"
          [name, *keyword_names(node).map { |keyword| "#{name}(#{keyword}:)" }]
        end.uniq
      end

      # Whether the script asks chi for text of the user's sessions. As #names
      # it can miss one, and a script can open the session files by itself.
      def reads_text?
        calls.any? do |node|
          next false unless TEXT_READS.key?(node.name) && place_called(node)&.owner == "Pages::Runtime"

          keyword = TEXT_READS[node.name]
          keyword.nil? || asks?(node, keyword)
        end
      end

      private

      # Whether +node+ passes +keyword+ with anything but the literal false;
      # a ** may hold it.
      def asks?(node, keyword)
        Array(node.arguments&.arguments).grep(Prism::KeywordHashNode).flat_map(&:elements).any? do |pair|
          next true if pair.is_a?(Prism::AssocSplatNode)

          pair.key.is_a?(Prism::SymbolNode) && pair.key.unescaped == keyword && !pair.value.is_a?(Prism::FalseNode)
        end
      end

      def api = "page API"
      def docs = "docs/pages.md"
      def class_named(name) = self.class.class_named(name)
      def owner_called(node) = place_called(node)&.owner
      def owner_of(receiver) = place_of(receiver)&.owner

      # The page object +node+ is called on, or nil.
      def place_called(node)
        return place_of(node.receiver) if node.receiver

        START if WORDS.include?(node.name) && !@own.include?(node.name)
      end

      # The page object an expression gives, or nil.
      def place_of(node)
        case node
        when Prism::CallNode then place_called(node)&.member(node.name)
        when Prism::LocalVariableReadNode then place_held(node)
        end
      end

      # What a local holds, when one thing sets it: a write that ended before
      # this read (so a value that names the local itself, or a later one,
      # can't lead back here), or the block it is the first parameter of.
      def place_held(read)
        setter, another = @setters[@variables[read]]
        return nil if another

        case setter
        when Prism::LocalVariableWriteNode then place_of(setter.value) if setter.location.end_offset <= read.location.start_offset
        when Prism::RequiredParameterNode
          call = @yielding[setter]
          call && place_called(call)&.member(:"#{call.name}{}")
        end
      end

      # Which local each read means, and what sets it: Ruby's scopes, so a
      # block's own `list` isn't the script's.
      def read_locals
        queue = [[@result.value, []]]
        while (node, scopes = queue.pop)
          scopes += [node] if node.respond_to?(:locals) && !node.is_a?(Prism::BlockParametersNode)
          note_local(node, scopes)
          queue.concat(node.compact_child_nodes.map { |child| [child, scopes] })
        end
      end

      def note_local(node, scopes)
        case node
        when Prism::LocalVariableReadNode then @variables[node] = [scopes[-1 - node.depth], node.name]
        when Prism::LocalVariableWriteNode, Prism::LocalVariableTargetNode, Prism::LocalVariableOrWriteNode,
             Prism::LocalVariableAndWriteNode, Prism::LocalVariableOperatorWriteNode
          @setters[[scopes[-1 - node.depth], node.name]] << node
        when Prism::RequiredParameterNode, Prism::OptionalParameterNode, Prism::RestParameterNode, Prism::BlockParameterNode,
             Prism::RequiredKeywordParameterNode, Prism::OptionalKeywordParameterNode, Prism::KeywordRestParameterNode
          @setters[[scopes.last, node.name]] << node
        when Prism::CallNode
          first = node.block.parameters if node.block.is_a?(Prism::BlockNode)
          first = first.parameters&.requireds&.first if first.is_a?(Prism::BlockParametersNode)
          @yielding[first] = node if first.is_a?(Prism::RequiredParameterNode)
        end
      end
    end
  end
end
