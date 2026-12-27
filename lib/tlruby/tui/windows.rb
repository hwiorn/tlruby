# frozen_string_literal: true

module TLRuby
  module TUI
    # The windows that are loaded when first opened, so that the screen does not
    # wait for them. Asking whether something is one of these loads it, so the
    # screen asks only when there is a window to ask about.
    autoload :HooksWindow, "#{__dir__}/hooks_window"
    autoload :McpWindow, "#{__dir__}/mcp_window"
    autoload :SessionBrowser, "#{__dir__}/session_details"
    autoload :SessionDetails, "#{__dir__}/session_details"
    autoload :SkillsWindow, "#{__dir__}/skills_window"
    autoload :TodoEditor, "#{__dir__}/todo_editor"
  end
end
