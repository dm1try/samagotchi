# frozen_string_literal: true

module Samagotchi
  module Testing
    # The cases a bundle's audience must pass whatever its projector does
    # (Testing::Audience#probe): each is the owner's events or a finished
    # turn's messages, the text it must never show and the text it must
    # (so a projector that drops everything doesn't pass by showing
    # nothing). Core's stages hold them for a projector that keeps a reply's
    # text where the contract says (Bridge::AudienceContract::REPLY_TEXT); a
    # projector that copies it anywhere else fails the key-block cases.
    module AudienceProbes
      Probe = Data.define(:name, :events, :messages, :never, :must_see)

      module_function

      # @param author [String] the viewer's author stamp (their own turns)
      # @param owner_secret [String] the owner's literal the gate redacts
      # @return [Array<Probe>]
      def all(author:, owner_secret:)
        [key_block_chunks(author), secret_chunks(author, owner_secret), key_block_items(author), tool_rows(author)]
      end

      def turn(id, author, prompt = "show me")
        { type: :turn_started, turn_id: id, prompt: prompt, author: author, origin: { client_id: "web:tab", author: author } }
      end

      def chunk(text) = { type: :generation_chunk, text: text, iteration: 1 }

      def done(id) = { type: :turn_completed, turn_id: id }

      def key_block_chunks(author)
        Probe.new(name: "a private key block streamed over two chunks", messages: [],
                  events: [turn("k1", author), chunk("Here:\n-----BEGIN OPENSSH PRIVATE KEY-----\nKEYBODYONE"),
                           chunk("KEYBODYTWO\n-----END OPENSSH PRIVATE KEY-----\nafter-key\n"), done("k1")],
                  never: %w[KEYBODYONE KEYBODYTWO], must_see: %w[after-key])
      end

      def secret_chunks(author, secret)
        half = secret.size / 2
        Probe.new(name: "the owner's secret streamed over two chunks", messages: [],
                  events: [turn("s1", author), chunk("it is #{secret[0...half]}"), chunk("#{secret[half..]} done-secret\n"),
                           done("s1")],
                  never: [secret, secret[half..]], must_see: %w[done-secret])
      end

      def key_block_items(author)
        calls = [{ id: "c1", name: "read", arguments: { path: "a.txt" } }]
        Probe.new(name: "a private key block across a finished turn's two replies", events: [],
                  messages: [{ role: "user", content: "keys please", turn_id: "i1", author: author },
                             { role: "model", content: "Here:\n-----BEGIN RSA PRIVATE KEY-----\nKEYITEMONE\n", tool_calls: calls },
                             { role: "tool_response", content: "[read]\nfile text", tool_call_id: "c1" },
                             { role: "model", content: "KEYITEMTWO\n-----END RSA PRIVATE KEY-----\nafter-items" }],
                  never: %w[KEYITEMONE KEYITEMTWO], must_see: %w[after-items])
      end

      def tool_rows(author)
        Probe.new(name: "a tool's arguments and output", messages: [],
                  events: [turn("t1", author),
                           { type: :tool_call_started, tool: "execute", params: "cat ARGS-SECRET", iteration: 1, call_index: 0,
                             view: { command: "cat ARGS-SECRET" } },
                           { type: :tool_call_completed, output: "OUTPUT-SECRET", iteration: 1, call_index: 0,
                             activity: { status: "ok", action: "Ran", params: "cat ARGS-SECRET" } },
                           chunk("after-tool\n"), done("t1")],
                  never: %w[ARGS-SECRET OUTPUT-SECRET], must_see: %w[after-tool])
      end
    end
  end
end
