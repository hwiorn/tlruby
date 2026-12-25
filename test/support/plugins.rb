# frozen_string_literal: true

# Five plugins of the kinds a mod usually is, for the tests only: a status
# item, a side panel, one that intercepts a tool, one that changes the words on
# the screen and one that replaces the input box.
module TestPlugins
  class StatusItem
    def name = "clock"

    def apply(context)
      context.screen.place(:status_items) do |state, _width, _room|
        state.again_in(1.0)
        [[["#{state.turns} turns · #{state.seconds.to_i}s", :dim]]]
      end
    end
  end

  class SidePanel
    def name = "todo"

    def apply(context)
      context.screen.place(:side_panel, order: 1) do |state, width, room|
        rows = state.tools.map { |tool| [["• #{tool}"[0, width], :tool]] }
        [[["Running"[0, width], :heading]], *rows].take(room)
      end
    end
  end

  class Interception
    def name = "guard"

    def apply(context)
      context.around("tool", only: "bash", guard: true) do |call, following|
        next TLRuby::Tools::Result.text("blocked by guard", is_error: true) if
          call.arguments["command"].to_s.include?("rm -rf")

        following.call(call)
      end
    end
  end

  class ChangedTexts
    def name = "words"

    def apply(context)
      context.screen.effect(:status_words) do |scene|
        [[scene.text.sub("Thinking", "Polishing the ruby"), :tool]]
      end
    end
  end

  class InputBox
    def name = "boxed"

    # Draws a box with a corner of its own and sends what Enter finds.
    class Box
      def draw(given)
        rows = [[["╭#{"─" * [given.width - 1, 0].max}", :dim]], *given.rows]
        TLRuby::TUI::Parts::Drawn.new(rows: rows.take(given.height), cursor: [given.cursor[0], given.cursor[1] + 1])
      end

      def key(name, _modifiers, given)
        case name
        when :enter then [:submit, given.text]
        when "!" then [:replace_text, "#{given.text}!"]
        else :pass
        end
      end
    end

    def apply(context)
      context.screen.replace(:input_box, version: 1, with: Box.new)
    end
  end
end
