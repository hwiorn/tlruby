# frozen_string_literal: true

require "ratatui"
require "ratatui/textarea"
require "ratatui/tui_widgets"
require_relative "transcript"

module TLRuby
  module TUI
    # One line of text that is edited: a Ratatui::TextArea that answers to the
    # actions of the input box, with what it lacks of them, the killed text that
    # is put back and the jump to a character.
    class LineInput
      MOVES = {
        "tui.editor.cursorLeft" => :back, "tui.editor.cursorRight" => :forward,
        "tui.editor.cursorWordLeft" => :word_back, "tui.editor.cursorWordRight" => :word_forward,
        "tui.editor.cursorLineStart" => :head, "tui.editor.cursorLineEnd" => :end
      }.freeze
      DELETIONS = { "tui.editor.deleteCharBackward" => :delete_char,
                    "tui.editor.deleteCharForward" => :delete_next_char }.freeze
      # What each takes away can be put back, and whether it stood before the cursor.
      KILLS = { "tui.editor.deleteWordBackward" => [:delete_word, true],
                "tui.editor.deleteWordForward" => [:delete_next_word, false],
                "tui.editor.deleteToLineStart" => [:delete_line_by_head, true],
                "tui.editor.deleteToLineEnd" => [:delete_line_by_end, false] }.freeze #: Hash[String, [Symbol, bool]]
      JUMPS = { "tui.editor.jumpForward" => :forward, "tui.editor.jumpBackward" => :back }.freeze

      # @dynamic area
      attr_reader :area

      def initialize(text = "")
        @area = Ratatui::TextArea.new([text])
        @area.move_cursor(:end)
        @kills = [] #: Array[String]
        @last = nil #: Symbol?
        @jump = nil #: Symbol?
      end

      def text = @area.text

      def cursor = @area.cursor

      # Whether +action+ is one that a single line has.
      def self.action?(action)
        MOVES.key?(action) || DELETIONS.key?(action) || KILLS.key?(action) || JUMPS.key?(action) ||
          %w[tui.editor.yank tui.editor.yankPop tui.editor.undo].include?(action)
      end

      def perform(action)
        waiting = @jump
        @jump = nil
        last = @last
        @last = nil
        if (move = MOVES[action] || DELETIONS[action])
          MOVES.key?(action) ? @area.move_cursor(move) : @area.public_send(move)
        elsif (kill = KILLS[action])
          kill(kill[0], kill[1], joined: last == :kill)
        elsif JUMPS.key?(action)
          # Either jump key ends the wait for a character.
          @jump = JUMPS[action] unless waiting
        elsif action == "tui.editor.undo" then @area.undo
        elsif action == "tui.editor.yank" then yank
        elsif action == "tui.editor.yankPop" && last == :yank then yank_pop
        end
      end

      # One typed character, which may be what a jump waits for.
      def type(character)
        move = @jump
        @jump = @last = nil
        move ? jump(move, character) : @area.insert_str(character)
      end

      def insert_paste(text)
        @jump = @last = nil
        @area.insert_str(text)
      end

      # Draws the line on row +y+ from column +x+ on, scrolled so that the cursor
      # is in sight, and returns the column of the cursor.
      def render(frame, x, y, width)
        return x unless width.positive?

        line = text
        at = cursor.fetch(1)
        # Nothing further away can be in sight.
        before = line[[at - (width * 4), 0].max.to_i...at].to_s.grapheme_clusters
        after = line[at, width * 4].to_s.grapheme_clusters
        hidden = 0
        seen = Cells.sum(before)
        before.each do |cluster|
          break if seen < width

          hidden += Cells.width(cluster)
          seen -= Cells.width(cluster)
        end
        after.pop while after.any? && seen + Cells.sum(after) > width
        drawn = before.join + after.join
        view = Ratatui::Widgets::ScrollView.new(hidden + width, 1)
        view.buffer.set_string(0, 0, drawn, Cells.style(:text))
        view.render(frame, Ratatui::Rect.new(x, y, width, 1), Ratatui::Widgets::ScrollViewState.new(x: hidden))
        x + seen
      end

      private

      def kill(name, before, joined:)
        was = text
        at = cursor.fetch(1)
        @area.public_send(name)
        gone = was.length - text.length
        return unless gone.positive?

        removed = was[before ? at - gone : at, gone].to_s
        if joined && (latest = @kills.pop)
          removed = before ? removed + latest : latest + removed
        end
        @kills << removed
        @last = :kill
      end

      def yank
        latest = @kills.last or return
        @area.insert_str(latest)
        @last = :yank
      end

      # Puts the entry before the yanked one in its place.
      def yank_pop
        @last = :yank
        return if @kills.size < 2

        @area.undo
        @kills.rotate!(-1)
        @area.insert_str(@kills.fetch(-1))
      end

      def jump(move, character)
        line = text
        at = cursor.fetch(1)
        found = move == :forward ? line.index(character, at + 1) : (line.rindex(character, at - 1) if at.positive?)
        return unless found

        @area.move_cursor(move) while move == :forward ? cursor.fetch(1) < found : cursor.fetch(1) > found
      end
    end
  end
end
