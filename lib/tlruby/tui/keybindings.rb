# frozen_string_literal: true

# Pi's action names, default keys, key names and keybindings.json
# (packages/tui/src/keybindings.ts and keys.ts and
# packages/coding-agent/src/core/keybindings.ts, key-id-schema.ts and
# utils/wsl.ts at 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See
# NOTICE.

require "rbconfig"
require_relative "../config"
require_relative "../profile"
require_relative "key_claims"
require_relative "transcript"

module TLRuby
  module TUI
    # Which keys do what: Pi's defaults and the user's keybindings.json.
    class Keybindings
      FILE = "keybindings.json"
      NONE = [] #: Array[String]
      KEY_NAMES = { "escape" => "Esc", "up" => "↑", "down" => "↓", "pageUp" => "PgUp", "pageDown" => "PgDn" }.freeze

      # What tlruby does with a key and the keys it has when nothing is set, in
      # the order in which a key with several actions goes to them, which is
      # Pi's. The history search and the view of the keys are tlruby's own. The
      # keys of the conversation go before those of the input box, as in Pi's full
      # screen.
      DEFAULTS = {
        "app.interrupt" => %w[escape], "app.exit" => %w[ctrl+d], "tui.editor.historyPrevious" => NONE,
        "tui.editor.historyNext" => NONE, "app.message.followUp" => %w[alt+enter], "app.clear" => %w[ctrl+c],
        "app.suspend" => %w[ctrl+z], "app.editor.external" => %w[ctrl+g], "app.message.dequeue" => %w[alt+up],
        "app.history.search" => %w[ctrl+r], "app.help.show" => %w[?], "tui.editor.undo" => %w[ctrl+- ctrl+7],
        "app.clipboard.pasteImage" => %w[ctrl+v],
        "tui.editor.deleteToLineEnd" => %w[ctrl+k], "tui.editor.deleteToLineStart" => %w[ctrl+u],
        "tui.editor.deleteWordBackward" => %w[ctrl+w alt+backspace],
        "tui.editor.deleteWordForward" => %w[alt+d alt+delete],
        "tui.editor.deleteCharBackward" => %w[backspace shift+backspace],
        "tui.editor.deleteCharForward" => %w[delete shift+delete ctrl+d], "tui.editor.yank" => %w[ctrl+y],
        "tui.editor.yankPop" => %w[alt+y], "tui.editor.cursorLineStart" => %w[home ctrl+a],
        "tui.editor.cursorLineEnd" => %w[end ctrl+e],
        "tui.editor.cursorWordLeft" => %w[alt+left ctrl+left alt+b],
        "tui.editor.cursorWordRight" => %w[alt+right ctrl+right alt+f],
        "tui.input.newLine" => %w[shift+enter ctrl+j], "tui.input.submit" => %w[enter],
        "tui.editor.cursorUp" => %w[up], "tui.editor.cursorDown" => %w[down],
        "tui.editor.cursorRight" => %w[right ctrl+f], "tui.editor.cursorLeft" => %w[left ctrl+b],
        "tui.altScreen.pageUp" => %w[pageUp], "tui.altScreen.pageDown" => %w[pageDown],
        "tui.altScreen.top" => %w[ctrl+home], "tui.altScreen.bottom" => %w[ctrl+end], "app.message.copy" => %w[ctrl+x],
        "app.tools.expand" => %w[ctrl+o],
        "tui.editor.pageUp" => %w[pageUp ctrl+pageUp], "tui.editor.pageDown" => %w[pageDown ctrl+pageDown],
        "tui.editor.jumpForward" => ["ctrl+]"], "tui.editor.jumpBackward" => ["ctrl+alt+]"],
        "tui.altScreen.search" => %w[ctrl+shift+f], "tui.altScreen.searchNext" => %w[enter ctrl+g],
        "tui.altScreen.searchPrevious" => %w[shift+enter ctrl+shift+g], "tui.altScreen.searchClose" => %w[escape],
        "tui.input.tab" => %w[tab],
        "tui.select.up" => %w[up], "tui.select.down" => %w[down],
        "tui.select.pageUp" => %w[pageUp], "tui.select.pageDown" => %w[pageDown],
        "tui.select.confirm" => %w[enter], "tui.select.cancel" => %w[escape ctrl+c],
        "app.model.select" => %w[ctrl+l],
        "app.model.cycleForward" => %w[ctrl+p], "app.model.cycleBackward" => %w[shift+ctrl+p],
        # tlruby's own, in the list of sessions.
        "app.session.expand" => %w[ctrl+e], "app.session.transcript" => %w[ctrl+t],
        # Pi's, in the list of sessions. The list takes them before the keys
        # that leave the program or search the history.
        "app.session.rename" => %w[ctrl+r], "app.session.delete" => %w[ctrl+d],
        "app.session.deleteNoninvasive" => %w[ctrl+backspace],
        # tlruby's own, over the input box.
        "app.todo.toggle" => %w[alt+t], "app.children.list" => %w[alt+a]
      }.freeze

      # Where Pi's keys on Windows and under WSL differ, as its
      # core/keybindings.ts sets them. Those of actions that are not bound yet
      # take effect once DEFAULTS names them.
      PI_WINDOWS = {
        "app.model.cycleBackward" => %w[alt+p], "app.message.followUp" => %w[ctrl+q],
        "app.message.dequeue" => %w[alt+q], "app.clipboard.pasteImage" => %w[alt+v ctrl+v],
        "tui.altScreen.previousPrompt" => %w[ctrl+up], "tui.altScreen.nextPrompt" => %w[ctrl+down],
        "tui.altScreen.search" => %w[ctrl+f]
      }.freeze
      # Native Windows cannot suspend, so Ctrl+Z undoes there; Windows Terminal
      # keeps Ctrl+- for itself, so WSL has Alt+Z. Ctrl+7 stays for undo.
      PLATFORM_KEYS = {
        windows: PI_WINDOWS.merge("tui.editor.undo" => %w[ctrl+z ctrl+7], "app.suspend" => NONE).freeze,
        wsl: PI_WINDOWS.merge("tui.editor.undo" => %w[alt+z ctrl+7]).freeze,
        unix: {} #: Hash[String, Array[String]]
      }.freeze
      WSL_VARIABLES = %w[WSL_DISTRO_NAME WSL_INTEROP WSLENV].freeze

      # Pi's actions that tlruby does not have yet. A file may name them.
      LATER = %w[
        tui.input.copy tui.altScreen.halfPageUp
        tui.altScreen.halfPageDown tui.altScreen.lineUp tui.altScreen.lineDown tui.altScreen.previousPrompt
        tui.altScreen.nextPrompt app.thinking.cycle app.thinking.save
        app.thinking.toggle
        app.session.toggleNamedFilter app.session.new app.session.tree
        app.session.fork app.session.resume app.tree.foldOrUp app.tree.unfoldOrDown app.tree.editLabel
        app.tree.toggleLabelTimestamp app.session.togglePath app.session.toggleSort app.models.save
        app.models.enableAll app.models.clearAll
        app.models.toggleProvider app.models.reorderUp app.models.reorderDown app.tree.filter.default
        app.tree.filter.noTools app.tree.filter.userOnly app.tree.filter.labeledOnly app.tree.filter.all
        app.tree.filter.cycleForward app.tree.filter.cycleBackward
      ].freeze

      # The names Pi used before its actions had dots, which its files may hold.
      RENAMED = {
        **%w[cursorUp cursorDown cursorLeft cursorRight cursorWordLeft cursorWordRight cursorLineStart cursorLineEnd
             jumpForward jumpBackward pageUp pageDown deleteCharBackward deleteCharForward deleteWordBackward
             deleteWordForward deleteToLineStart deleteToLineEnd yank yankPop undo]
          .to_h { |name| [name, "tui.editor.#{name}"] },
        **%w[newLine submit tab copy].to_h { |name| [name, "tui.input.#{name}"] },
        "selectUp" => "tui.select.up", "selectDown" => "tui.select.down", "selectPageUp" => "tui.select.pageUp",
        "selectPageDown" => "tui.select.pageDown", "selectConfirm" => "tui.select.confirm",
        "selectCancel" => "tui.select.cancel", "interrupt" => "app.interrupt", "clear" => "app.clear",
        "exit" => "app.exit", "suspend" => "app.suspend", "cycleThinkingLevel" => "app.thinking.cycle",
        "cycleModelForward" => "app.model.cycleForward", "cycleModelBackward" => "app.model.cycleBackward",
        "selectModel" => "app.model.select", "expandTools" => "app.tools.expand",
        "toggleThinking" => "app.thinking.toggle", "toggleSessionNamedFilter" => "app.session.toggleNamedFilter",
        "externalEditor" => "app.editor.external", "followUp" => "app.message.followUp",
        "dequeue" => "app.message.dequeue", "pasteImage" => "app.clipboard.pasteImage",
        "newSession" => "app.session.new", "tree" => "app.session.tree", "fork" => "app.session.fork",
        "resume" => "app.session.resume", "treeFoldOrUp" => "app.tree.foldOrUp",
        "treeUnfoldOrDown" => "app.tree.unfoldOrDown", "treeEditLabel" => "app.tree.editLabel",
        "treeToggleLabelTimestamp" => "app.tree.toggleLabelTimestamp",
        "toggleSessionPath" => "app.session.togglePath", "toggleSessionSort" => "app.session.toggleSort",
        "renameSession" => "app.session.rename", "deleteSession" => "app.session.delete",
        "deleteSessionNoninvasive" => "app.session.deleteNoninvasive"
      }.freeze

      # How the view of the keys names what each does.
      HELP = {
        "Send" => { "tui.input.submit" => "send", "tui.input.newLine" => "new line",
                    "app.message.followUp" => "queue next cut after this run",
                    "app.message.dequeue" => "take back queued cuts" },
        "Input" => { "tui.editor.historyPrevious" => "older input", "tui.editor.historyNext" => "newer input",
                     "app.history.search" => "search history", "app.editor.external" => "external editor",
                     "app.clipboard.pasteImage" => "paste an image or text",
                     "app.help.show" => "show these keys" },
        "Move" => { "tui.editor.cursorUp" => "cursor up", "tui.editor.cursorDown" => "cursor down",
                    "tui.editor.cursorLeft" => "cursor left", "tui.editor.cursorRight" => "cursor right",
                    "tui.editor.cursorWordLeft" => "word left", "tui.editor.cursorWordRight" => "word right",
                    "tui.editor.cursorLineStart" => "line start", "tui.editor.cursorLineEnd" => "line end",
                    "tui.editor.pageUp" => "page up", "tui.editor.pageDown" => "page down",
                    "tui.editor.jumpForward" => "jump to a character",
                    "tui.editor.jumpBackward" => "jump back to one" },
        "Edit" => { "tui.editor.deleteCharBackward" => "delete", "tui.editor.deleteCharForward" => "delete ahead",
                    "tui.editor.deleteWordBackward" => "delete word",
                    "tui.editor.deleteWordForward" => "delete word ahead",
                    "tui.editor.deleteToLineStart" => "delete to line start",
                    "tui.editor.deleteToLineEnd" => "delete to line end", "tui.editor.yank" => "yank",
                    "tui.editor.yankPop" => "older yank", "tui.editor.undo" => "undo" },
        "Lists" => { "tui.input.tab" => "complete", "tui.select.up" => "item above",
                     "tui.select.down" => "item below", "tui.select.pageUp" => "items above",
                     "tui.select.pageDown" => "items below", "tui.select.confirm" => "choose",
                     "tui.select.cancel" => "close the list", "app.session.expand" => "session details",
                     "app.session.transcript" => "session transcript", "app.session.rename" => "rename session",
                     "app.session.delete" => "delete session",
                     "app.session.deleteNoninvasive" => "delete session with nothing searched" },
        "Conversation" => { "tui.altScreen.pageUp" => "scroll up", "tui.altScreen.pageDown" => "scroll down",
                            "tui.altScreen.top" => "to the start", "tui.altScreen.bottom" => "to the end",
                            "tui.altScreen.search" => "search", "app.message.copy" => "copy the last answer",
                            "app.tools.expand" => "open or close thinking and tool output" },
        "Run" => { "app.interrupt" => "stop the run", "app.clear" => "clear, twice quits",
                   "app.exit" => "quit when empty", "app.suspend" => "suspend",
                   "app.model.select" => "choose a model", "app.model.cycleForward" => "next model",
                   "app.model.cycleBackward" => "previous model", "app.todo.toggle" => "fold the to-do list" }
      }.freeze

      MODIFIERS = %w[ctrl shift alt super].freeze
      SYMBOLS = %q(`-=[]\;',./!@#$%^&*()_+|~{}:<>?).chars.freeze
      NAMED = (%w[escape esc enter return tab space backspace delete insert clear home end pageUp pageDown up down
                  left right] + (1..12).map { |number| "f#{number}" }).freeze
      # A key name as Pi's schema has it: modifiers, none twice, then the key.
      KEY_ID = /\A(?!.*(?:ctrl\+.*ctrl\+|shift\+.*shift\+|alt\+.*alt\+|super\+.*super\+))
                (?:(?:ctrl|shift|alt|super)\+){0,4}(?:[a-z0-9]|#{Regexp.union(SYMBOLS + NAMED).source})\z/x
      # Where the terminal's name of a key is not Pi's.
      TERMINAL_NAMES = { esc: "escape", page_up: "pageup", page_down: "pagedown", back_tab: "tab",
                         keypad_begin: "clear" }.freeze
      # Without the enhanced keyboard a terminal sends one byte for Ctrl and a
      # symbol, read as Ctrl and a digit, and may send Ctrl+H for Backspace.
      CONTROL_BYTES = { "4" => ["\\"], "5" => ["]"], "6" => ["^"], "7" => %w[- _], "h" => ["backspace"] }.freeze

      # @dynamic problems, clash
      # What of the file was ignored, to be shown.
      attr_reader :problems
      # One line of the keys the file asks for that it cannot have, or nil.
      attr_reader :clash

      # The keys with the keybindings.json of the profile's +folder+. A file
      # that cannot be read leaves the defaults.
      def self.load(home, env, folder: Profile.select(home: home, env: env).folder)
        platform = platform(env)
        return new(env: env, platform: platform) unless folder

        user = Config::Source.new(File.join(folder, FILE)).read(encoding: "BOM|UTF-8") || {}
        new(user, env: env, platform: platform)
      rescue Config::Invalid => error
        new(env: env, platform: platform, problems: ["#{error.message}; the default keys are used"])
      end

      # Whose default keys apply: :windows, :wsl or :unix. +release+ is what
      # the kernel says about itself, read from /proc/version when not given.
      def self.platform(env, host: RbConfig::CONFIG.fetch("host_os"), release: nil)
        return :windows if host.match?(/mswin|mingw/)
        return :unix unless host.start_with?("linux")
        return :wsl if WSL_VARIABLES.any? { |name| !env[name].to_s.empty? }

        (release || kernel_release).match?(/microsoft|wsl/i) ? :wsl : :unix
      end

      def self.kernel_release
        File.read("/proc/version")
      rescue SystemCallError
        ""
      end
      private_class_method :kernel_release

      def self.id(modifiers, base) = [*(MODIFIERS & modifiers), base].join("+")

      # A key name in one spelling.
      def self.parse(key)
        base = key.downcase
        modifiers = [] #: Array[String]
        while (modifier = MODIFIERS.find { |name| base.start_with?("#{name}+") })
          modifiers << modifier
          base = base.delete_prefix("#{modifier}+")
        end
        id(modifiers, { "esc" => "escape", "return" => "enter" }.fetch(base, base))
      end

      def initialize(user = {}, env: nil, problems: [], platform: nil)
        @problems = problems.map { |problem| TUI.clean(problem).delete("\n") }
        platform ||= env ? Keybindings.platform(env) : :unix
        @keys = defaults(platform)
        claims = Claims.new(@keys, defaults(platform), take(user))
        @clash = claims.clash
        @actions = Claims::PLACES.to_h { |place| [place, index(claims, place)] }
      end

      # What the start of a conversation says about the keys, with those in use.
      def hint
        [hint_of("tui.input.submit", "send"), hint_of("tui.input.newLine", "new line"),
         hint_of("app.interrupt", "interrupt"), hint_of("app.clear", "twice quit", 1)].compact.join(" · ")
      end

      # What a folded skill says of the key that opens it, nil without one.
      def expand_hint = hint_of("app.tools.expand", "to expand", 1)

      # The keys of an action, as they are written.
      def keys(action) = @keys.fetch(action, NONE)

      # The first key of an action as a hint on the screen names it, "Ctrl+End",
      # or nil without one.
      def name_of(action)
        key = keys(action).first or return
        key.split(/\+(?=.)/).map { |part| KEY_NAMES.fetch(part) { part.capitalize } }.join("+")
      end

      # What the key the terminal reports does where it is read, +place+ being
      # one of Claims::PLACES, the first being the one that goes before the
      # others.
      def actions(name, modifiers, place = :box)
        base, held = pressed(name, modifiers)
        return [] unless (held - MODIFIERS).empty?

        there = @actions.fetch(place)
        found = there[Keybindings.id(held, base)]
        # A symbol that takes Shift to type is named by itself.
        found ||= there[base] if held == ["shift"] && SYMBOLS.include?(base)
        found ||= control_byte(there, held, base) if held.include?("ctrl")
        found || NONE
      end

      # Pi's way out for a file that sends with Shift+Enter: there a backslash
      # before Enter sends.
      def submits_after_backslash?(name, modifiers)
        base, held = pressed(name, modifiers)
        Keybindings.id(held, base) == "enter" &&
          keys("tui.input.submit").any? { |key| %w[shift+enter shift+return].include?(key) }
      end

      # One line for each group of actions that have keys.
      def help
        HELP.filter_map do |group, labels|
          entries = labels.filter_map do |action, label|
            "#{keys(action).join(", ")} #{label}" unless keys(action).empty?
          end
          "#{group}: #{entries.join(" · ")}" unless entries.empty?
        end
      end

      private

      # What an old terminal means by Ctrl and this digit or letter.
      def control_byte(there, held, base)
        held -= ["ctrl"] if base == "h"
        CONTROL_BYTES[base]&.filter_map { |symbol| there[Keybindings.id(held, symbol)] }&.first
      end

      def defaults(platform)
        DEFAULTS.merge(PLATFORM_KEYS.fetch(platform).slice(*DEFAULTS.keys))
      end

      # "shift+enter or ctrl+j new line", or nil for an action with no key.
      def hint_of(action, what, count = 2)
        shown = keys(action).first(count).map { |key| key == "escape" ? "esc" : key }
        "#{shown.join(" or ")} #{what}" unless shown.empty?
      end

      # The actions the file gives keys of their own.
      def take(user)
        taken = [] #: Array[String]
        user.each do |name, value|
          next if name == "$schema"

          action = RENAMED.fetch(name, name)
          next if action != name && user.key?(action)
          next refuse("unknown action \"#{name}\"; ignored") unless DEFAULTS.key?(action) || LATER.include?(action)

          keys = checked(name, value) or next
          @keys[action] = keys
          taken << action if DEFAULTS.key?(action)
        end
        taken
      end

      def checked(action, value)
        keys = value.is_a?(Array) ? value : [value]
        unless keys.all?(String)
          return refuse("\"#{action}\" must be a key or a list of keys; its default keys are used")
        end

        bad = keys.find { |key| !(key.valid_encoding? && KEY_ID.match?(key)) }
        return refuse("\"#{action}\" has a bad key name \"#{bad}\"; its default keys are used") if bad

        keys.uniq
      end

      def refuse(problem)
        @problems << TUI.clean("#{FILE}: #{problem}").delete("\n")
        nil
      end

      # For each key its actions in +place+: those of an empty box, then those
      # that asked for it, then those that have it by default.
      def index(claims, place)
        actions = {} #: Hash[String, Array[String]]
        DEFAULTS.each_key do |action|
          spelled = keys(action).map { |key| Keybindings.parse(key) }
          spelled.each { |key| (actions[key] ||= []) << action unless claims.gone?(action, key, place) }
        end
        claimed = claims.claimed
        claimed.values.flatten.uniq.each do |key|
          found = actions[key] or next

          first, rest = found.partition { |action| Claims::EMPTY_ONLY.include?(action) }
          asked, others = rest.partition { |action| claimed[action]&.include?(key) }
          actions[key] = first + asked + others
        end
        actions
      end

      # The terminal's key in Pi's words: its name and the modifiers held.
      def pressed(name, modifiers)
        held = modifiers.map(&:to_s)
        if name.is_a?(Symbol)
          held |= ["shift"] if name == :back_tab
          return [TERMINAL_NAMES.fetch(name, name.to_s), held]
        end
        return ["space", held] if name == " "

        base = name.downcase
        held |= ["shift"] if base != name
        [base, held]
      end
    end
  end
end
