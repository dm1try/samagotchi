# frozen_string_literal: true

module Samagotchi
  module Plugin
    # Whether a plugin's ctx.conversation edit put a changed stored
    # conversation in place on this thread (messages-edit P5): the Engine's
    # seat marks it (#changed!), SessionCommands reads it around a plugin's
    # command (#watch): the worker saves, the page reads the session again,
    # the rollback window closes. Its own small file: SessionCommands
    # loads it at a plugin's first command, without the edits' core (the
    # bundle test kit never does).
    module ConversationChange
      # Thread.current key.
      KEY = :samagotchi_plugin_conversation_changed

      module_function

      # Mark this thread: a plugin's edit changed the stored conversation.
      def changed! = Thread.current[KEY] = true

      # Run +block+ and say whether a plugin's edit changed the stored
      # conversation on this thread meanwhile.
      # @return [Array(Object, Boolean)] the block's value and the flag
      def watch
        Thread.current[KEY] = nil
        value = yield
        [value, Thread.current[KEY] == true]
      ensure
        Thread.current[KEY] = nil
      end
    end
  end
end
