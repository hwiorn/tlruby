# frozen_string_literal: true

# Plugins for the tests that run the real program, chosen by name. The one that
# records writes the events it hears to the file TLRUBY_TEST_EVENTS names.
module TestMods
  # A row above the input box, one below the status line and a status item.
  class Notes
    def name = "notes"

    def apply(context)
      context.screen.place(:above_input) { |_state, _width, _room| [[["placed by a plugin", :note]]] }
      context.screen.place(:below_input) { |state, _width, _room| [[["under: #{state.model}", :dim]]] }
      context.screen.place(:status_items) { |state, _width, _room| [[["turns #{state.turns}", :dim]]] }
      context.screen.place(:side_panel) { |_state, _width, _room| [[["side panel", :dim]]] }
    end
  end

  # An input box of its own, which sends what Enter finds.
  class Boxed
    class Box
      def draw(given)
        rows = [[["» #{given.text}"[0, given.width], :text]]]
        TLRuby::TUI::Parts::Drawn.new(rows: rows, cursor: [[given.text.size + 2, given.width].min, 0])
      end

      def key(name, _modifiers, given)
        name == :enter ? [:submit, given.text] : :pass
      end
    end

    def name = "boxed"

    def apply(context) = context.screen.replace(:input_box, version: 1, with: Box.new)
  end

  # A conversation of its own: one row for each entry.
  class Talk
    class View
      def draw(given)
        rows = given.entries.map { |kind, text| [["#{kind}> #{text.lines.first.to_s.chomp}"[0, given.width], :text]] }
        TLRuby::TUI::Parts::Drawn.new(rows: rows.last(given.height), cursor: nil)
      end
    end

    def name = "talk"

    def apply(context) = context.screen.replace(:conversation, version: 1, with: View.new)
  end

  # Other words while the model works, and another banner.
  class Shine
    def name = "shine"

    def apply(context)
      context.screen.effect(:status_words) { |scene| [["polishing: #{scene.text}", :tool]] }
      context.screen.effect(:banner) { |_scene| [[["a banner of a plugin", :tool]]] }
      context.screen.place(:tool_result) { |_state, _width, _room, tool| [[["seen #{tool.name}", :dim]]] }
    end
  end

  # A place that fails each time it is drawn.
  class Broken
    def name = "broken"

    def apply(context) = context.screen.place(:above_input) { |_state, _width, _room| raise "cannot draw" }
  end

  # An input box that fails each time it is drawn.
  class Crashbox
    class Box
      def draw(_given) = raise("no box")
    end

    def name = "crashbox"

    def apply(context) = context.screen.replace(:input_box, version: 1, with: Box.new)
  end

  # Says no to leaving the session, to going elsewhere in it and to a summary.
  class Keeper
    def name = "keeper"

    def apply(context)
      %w[session_before_switch session_before_fork session_before_tree session_before_compact].each do |event|
        context.on(event) { |_event| { cancel: true } }
      end
    end
  end

  # A status line of its own, a notice and a message the screen is not shown.
  class Bar
    class Line
      def draw(given)
        TLRuby::TUI::Parts::Drawn.new(rows: [[["BAR #{given.model}"[0, given.width], :dim]]], cursor: nil)
      end
    end

    def name = "bar"

    def apply(context)
      context.screen.replace(:status_line, version: 1, with: Line.new)
      context.screen.place(:notices) { |_state, _width, _room| [[["a notice of a plugin", :note]]] }
      context.on("before_agent_start") do |_event|
        { message: { custom_type: "bar", content: "a hidden word", display: false } }
      end
    end
  end

  # Takes a prompt that says "take me", so that nothing runs.
  class Taker
    def name = "taker"

    def apply(context)
      context.on("input") { |event| { action: "handled" } if event[:text] == "take me" }
    end
  end

  # Writes down every event it can hear.
  class Recorder
    def name = "recorder"

    def apply(context)
      path = ENV.fetch("TLRUBY_TEST_EVENTS")
      TLRuby::PiHooks::Events::ALL.each_value do |spec|
        next if spec.feature || spec.name == "user_bash"

        context.on(spec.name) do |event|
          told = [event[:type], *event.values_at(:reason, :name, :source).compact]
          File.write(path, "#{told.join(" ")}\n", mode: "a")
          nil
        end
      end
    end
  end

  # Blocks a command that removes, and answers one shell line itself.
  class Guard
    def name = "guard"

    def apply(context)
      context.on("tool_call", tool: "bash") do |event|
        { block: true, reason: "removing is not allowed" } if event[:input]["command"].start_with?("rm ")
      end
      context.on("user_bash") do |event|
        { result: { output: "answered by a hook", exit_code: 0 } } if event[:command] == "secret"
      end
    end
  end

  # A hook that does not come back in time to be waited for.
  class Slow
    def name = "slow"

    def apply(context) = context.on("tool_call", limit: 30) { |_event| sleep 30 }
  end

  # Shows what the program says of the conversation, which any plugin may hear.
  class Values
    def name = "values"

    def apply(context)
      said = [] #: Array[String]
      handle = context.screen.place(:notices) { |_state, _width, _room| said.map { |text| [[text, :note]] } }
      context.hook("status_values") do |values|
        said.replace(["told #{values[:provider]} of #{values[:context_window]} for #{values[:model_name]}",
                      "holds #{values[:context_tokens].inspect}, cost #{values[:cost]&.round(4).inspect}",
                      "back #{values[:screen_returns]}"])
        handle.changed
      end
    end
  end

  # Fails on those values, before whoever hears them after it.
  class BadValues
    def name = "bad_values"

    def apply(context)
      context.hook("status_values") { |_values| raise "no use for these values" }
    end
  end

  # Keeps a hook of the start or the end of a run, of the input or before a tool
  # call from coming back while a test says so, for what is typed in that moment.
  # TLRUBY_TEST_HELD names the folder: the test makes "<what>.hold", the hook
  # answers with "<what>.held" and waits until the first is gone. An input that
  # starts with "slow " is held, and one that starts with "slow drop" is then
  # taken for good.
  class Held
    def name = "held"

    def apply(context)
      folder = ENV.fetch("TLRUBY_TEST_HELD")
      context.on("before_agent_start", limit: 30) { hold(folder, "start") }
      context.on("agent_settled", limit: 30) { hold(folder, "settled") }
      context.on("tool_call", limit: 30) { hold(folder, "tool") }
      context.on("input", limit: 30) do |event|
        next unless event[:text].start_with?("slow ")

        hold(folder, "input")
        { action: "handled" } if event[:text].start_with?("slow drop")
      end
    end

    private

    def hold(folder, what)
      wanted = File.join(folder, "#{what}.hold")
      return unless File.exist?(wanted)

      File.write(File.join(folder, "#{what}.held"), "")
      sleep 0.01 while File.exist?(wanted)
      nil
    end
  end

  ALL = [Notes, Boxed, Talk, Shine, Broken, Crashbox, Keeper, Bar, Recorder, Guard, Slow, Taker, Values, BadValues, Held]
        .to_h { |mod| [mod.new.name, mod] }.freeze

  def self.named(names) = names.split(",").map { |name| ALL.fetch(name).new }
end
