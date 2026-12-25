# frozen_string_literal: true

require_relative "../tui/parts"
require_relative "../tui/transcript"
require_relative "../tui/motion"
require_relative "../git_state"
require_relative "../llm/window"
require_relative "status_area/colors"
require_relative "status_area/options"
require_relative "status_area/rows"

module TLRuby
  module Mods
    # The status area under the input box, a built-in mod that uses only what
    # every plugin may. Its first row takes the place of the status line and its
    # second is put below the input. Off by a setting or once it raised, the
    # built-in status line is what shows.
    #
    # What it cannot know by itself it hears through events: the program's
    # status_values and tool_result, and Pi's after_provider_response. What the
    # terminal can show it reads from the program's own TUI::Motion, at each
    # draw.
    class StatusArea
      NAME = "status-area"
      TOP = %i[profile model branch context].freeze
      # A screen with fewer rows than this has one row of status.
      LOW_SCREEN_ROWS = 16
      # How soon to look again while git is being read.
      WAIT_SECONDS = 0.1
      # The built-in tools that change no file.
      READ_ONLY = %w[read grep find ls glob tree].freeze
      # The second row with nothing to say.
      BLANK_RUN = [" ", :text] #: TUI::Runs::run
      BLANK = [[BLANK_RUN.freeze].freeze].freeze

      # +motion+ is what the program knows of the terminal, and +env+ its
      # environment. +profile+ is the name of the profile in use, shown unless it
      # is the default one. +clock+ tells the time limits are counted down
      # against.
      def initialize(cwd:, motion:, profile: nil, options: DEFAULTS, env: ENV.to_h, git: GitState.new(cwd),
                     clock: -> { Time.now })
        @profile = (Rows.shown(profile) if profile && profile != "default")
        @options = options
        @motion = motion
        @depth = Paint.depth(motion, env)
        @words = options.look ? options.look == :words : !marks?(env)
        @git = git
        @clock = clock
        # untyped: what an event carried, checked where it is read
        @values = {} #: Hash[Symbol, untyped]
        @rate = [] #: Array[LLM::Window]
        @waiting = nil #: LLM::Window?
        @handle = nil #: TUI::Slots::Handle?
        @unreported = nil #: StandardError?
        @broken = false
        @seen = nil #: [bool, Integer]?
        @stale = @poke = @low = false
        @background = nil #: Symbol?
        @drawn_rate = @rate
      end

      def name = NAME

      def apply(context)
        return unless @options.enabled

        @handle = context.screen.place(:below_input) { |view, width, _room, _tool| below(view, width) }
        context.screen.replace(:status_line, version: 1, with: self)
        listen(context)
        context.on_dispose { @git.close }
      end

      # The status line part. It has the place below the input drawn again when
      # the screen's height or the terminal's background is no longer what it
      # was, or something told the mod of is: the place keeps its row until it
      # is told. It is said here and not where it was heard, which may be a
      # hook's own thread.
      def draw(given)
        return built_in(given) if broken?

        guarded do
          height = given.screen_height
          low = !height.nil? && height < LOW_SCREEN_ROWS
          background = @motion.background
          changed if @poke || low != @low || background != @background || !@rate.equal?(@drawn_rate)
          @poke = false
          @low = low
          @background = background
          @drawn_rate = @rate
          items = low ? TOP + Rows::RIBBON : TOP
          row = fit(given.lead, items, given.model, given.width)
          TUI::Parts::Drawn.new(rows: [row], cursor: nil)
        end
      end

      private

      # Whether the locale of +env+ can show characters beyond ASCII.
      def marks?(env)
        name = %w[LC_ALL LC_CTYPE LANG].map { env[it].to_s }.find { !it.empty? }
        name.to_s.b.match?(/utf-?8/i)
      end

      def listen(context)
        context.hook("status_values") { |values| event { take(values) } }
        # Pi's event, raised for each response; a hook of it answers nothing.
        context.on("after_provider_response") do |response|
          event { answered(response) }
          nil
        end
        # A hook of this event may replace the result, so it answers nothing.
        context.hook("tool_result") do |outcome|
          event { stale unless READ_ONLY.include?(outcome.call.name) }
          nil
        end
      end

      # An event must not end what emits it. The error waits for the next
      # frame, where it is reported and the mod is dropped.
      def event
        yield
      rescue StandardError => error
        @broken = true
        @unreported = error
        @poke = true
      end

      # What raises here is reported by whoever asked for the rows.
      def guarded
        yield
      rescue StandardError
        @broken = true
        raise
      end

      # True once the mod failed. An error that no frame has reported yet is
      # raised to the one that asks.
      def broken?
        error = @unreported
        @unreported = nil
        raise error if error

        @broken
      end

      def built_in(given) = TUI::Parts::BUILT_IN.fetch(:status_line).draw(given)

      def below(view, width)
        return Array.new if broken?

        guarded do
          follow(view)
          view.again_in(WAIT_SECONDS) if @git.busy?
          now = @clock.call
          windows = @options.items.include?(:limits) ? live(now) : Array.new
          view.again_in(windows.map { tick(it.resets_at - now) }.min.to_f) unless windows.empty?
          next [] if @low || chosen(Rows::RIBBON).empty?

          # The row stays where there is nothing to say yet, so that the box
          # above does not move when there is.
          row = fit([], Rows::RIBBON, view.model, width)
          row.empty? ? BLANK : [row]
        end
      end

      # One row of +items+ in the colours of the background as it is now.
      def fit(lead, items, model, width)
        Rows.fit(lead, chosen(items), facts(model), width, colors: Colors.of(@motion.background), depth: @depth,
                                                           words: @words)
      end

      # Reads git again at the start and the end of a run, after each turn, after
      # a tool that may have written and when the terminal came back. Never while
      # nothing happens.
      def follow(view)
        seen = [view.running, view.turns] #: [bool, Integer]
        # A call that ended leaves this list, which has the row drawn again.
        view.tools
        return if seen == @seen && !@stale

        @seen = seen
        @stale = false
        @git.refresh
      end

      # The time until the words for +seconds+ left change.
      def tick(seconds)
        return 1.0 if seconds <= 60

        (seconds - (seconds.ceil / 60 * 60) + 1).to_f
      end

      def stale
        @stale = true
        @poke = true
      end

      def changed = @handle&.changed

      def take(values)
        forget_limits if @values.key?(:provider) && @values[:provider] != values[:provider]
        # The terminal was lent to another program, which may have moved the branch.
        stale if values.fetch(:screen_returns, 0) != @values.fetch(:screen_returns, 0)
        @values = values.to_h
        waiting(values[:limit_until])
        changed
      end

      def forget_limits
        @rate = []
      end

      def answered(response)
        headers = response[:headers]
        return unless headers

        @rate = LLM::Window.of_headers(headers, now: @clock.call)
      end

      def waiting(resets_at)
        @waiting = (LLM::Window.new(name: "usage", used: 1.0, resets_at: resets_at) if resets_at.is_a?(Time))
      end

      # The fullest window of each kind that has not started over.
      def live(now)
        [@waiting, *@rate].compact.select { it.resets_at > now }.group_by(&:name)
                                   .filter_map { |_, windows| windows.max_by { [it.used, it.resets_at] } }
      end

      def chosen(items) = items & @options.items

      def facts(model)
        window = count(@values[:context_window])
        now = @clock.call
        Rows::Facts.new(profile: @profile, model: named(Rows.shown(model.to_s)), branch: @git.snapshot,
                        context_tokens: count(@values[:context_tokens]), context_window: (window if window&.positive?),
                        cache_hit: (hit(@values[:last]) if @options.items.include?(:cache)),
                        cost: money(@values[:cost]), windows: live(now), now: now)
      end

      # +model+, an id with its level behind it, by the model's own name where
      # the program told one.
      def named(model)
        name = @values[:model_name]
        return model unless name.is_a?(String)

        _, split, level = model.rpartition(" · ")
        short = Rows.shown(name).delete_prefix("Claude ").delete_suffix(" (latest)")
        split.empty? ? short : "#{short}#{split}#{level}"
      end

      def count(value) = (value if value.is_a?(Integer) && value >= 0)

      def money(value) = (value if (value.is_a?(Integer) || value.is_a?(Float)) && value >= 0 && value.finite?)

      # The share of what the last request sent that the cache answered.
      def hit(usage)
        return unless usage

        sent = usage.input + usage.cache_read + usage.cache_write
        usage.cache_read.fdiv(sent) if sent.positive?
      end
    end
  end
end
