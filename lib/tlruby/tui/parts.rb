# frozen_string_literal: true

# What the built-in status line says follows Pi's footer
# (packages/coding-agent/src/modes/interactive/components/footer.ts at
# 9d2e941), MIT License, Copyright (c) 2026 Earendil Inc. See NOTICE.

require_relative "../watch"
require_relative "runs"
require_relative "transcript"

module TLRuby
  module TUI
    # The built-in parts of the screen that a plugin may replace whole. Each has
    # a contract with a version: what it is given, what it must give back, and
    # the actions whose keys it is never given, so that the program answers them
    # whatever is replaced. A question is not given to any part. The built-in
    # ones are written against the same contracts. A replacement that raises or
    # answers wrongly gives way to the part below it at once.
    class Parts
      # The box at the bottom: +rows+ are the editor's text already wrapped to
      # +width+, +cursor+ its column and row in them, +height+ the rows the box
      # may take, +text+ all of it. It gives rows and a cursor, and answers a
      # key with :pass, :handled, [:submit, text] or [:replace_text, text].
      InputGiven = Data.define(:width, :height, :rows, :cursor, :text)
      # The conversation: +entries+ as [kind, text], newest last, and +rows+ as
      # the built-in part shows them, already scrolled. +top_line+ is the first
      # line looked at, counted from 0, and +unseen+ says that something new
      # arrived below what is shown. It gives at most +height+ rows.
      ConversationGiven = Data.define(:width, :height, :entries, :rows, :top_line, :unseen)
      # The status row: +lead+ is the runs of what is running. It gives one row.
      # +screen_height+ is the rows of the whole screen, or nil when not said.
      StatusGiven = Data.define(:width, :height, :lead, :folder, :model, :tokens, :screen_height)

      class StatusGiven
        # @dynamic with, width, height, lead, folder, model, tokens, screen_height
        def initialize(width:, height:, lead:, folder:, model:, tokens:, screen_height: nil) = super
      end

      Drawn = Data.define(:rows, :cursor)

      # +version+ changes when what is given or must be given does.
      Contract = Data.define(:version, :given, :cursor, :passes)

      NONE = [] #: Array[String]
      NONE.freeze
      CONTRACTS = {
        input_box: Contract.new(version: 1, given: InputGiven, cursor: true,
                                passes: %w[app.interrupt app.clear].freeze),
        conversation: Contract.new(version: 1, given: ConversationGiven, cursor: false, passes: NONE),
        status_line: Contract.new(version: 1, given: StatusGiven, cursor: false, passes: NONE)
      }.freeze
      # The seconds a replaced part may take to draw.
      LIMIT = 0.004

      class InputBox
        def draw(given)
          ruled = given.height >= 3
          line = ["─" * given.width, :dim] #: Runs::run
          rule = [line.freeze].freeze
          rows = ruled ? [rule, *given.rows.take(given.height - 2), rule] : given.rows.take(given.height)
          column, row = given.cursor
          Drawn.new(rows: rows.freeze, cursor: [column, row + (ruled ? 1 : 0)].freeze)
        end
      end

      class Conversation
        def draw(given) = Drawn.new(rows: given.rows.last(given.height).freeze, cursor: nil)
      end

      # What runs at the left and the folder, the model and the tokens at the
      # right, by the rules of TUI::StatusLine: the folder, then the tokens,
      # then the model are left out until the rest fits.
      class StatusLine
        def draw(given)
          Drawn.new(rows: [row(given).freeze].freeze, cursor: nil)
        end

        private

        def row(given)
          lead = given.lead
          taken = lead.empty? ? 0 : Runs.cells(lead) + 3
          parts = fitting(given, taken)
          joined = parts.values.join("  ")
          if lead.empty?
            shown = Cells.fit(joined, given.width)
            if given.width >= TUI::StatusLine::WIDE_WIDTH
              pad = Cells.at_least(given.width - Cells.of(shown), 0)
              return [run("#{" " * pad}#{shown}", :dim)]
            end
            return [run(shown, :dim)]
          end

          gap = Cells.at_least(given.width - taken - cells(parts) + 2, 0)
          rest = parts.empty? ? "" : "#{" " * gap}#{joined}"
          [run(" ", :text), *lead, run(rest, :dim)]
        end

        def fitting(given, taken)
          parts = { folder: given.folder, model: given.model, tokens: given.tokens }.compact
          %i[folder tokens model].each do |part|
            break if taken + cells(parts) <= given.width

            parts.delete(part) if parts.size > 1 || !given.lead.empty?
          end
          parts
        end

        def cells(parts) = Cells.sum(parts.values.join("  ").grapheme_clusters)

        def run(said, style)
          made = [said, style] #: Runs::run
          made.freeze
        end
      end

      BUILT_IN = { input_box: InputBox.new, conversation: Conversation.new, status_line: StatusLine.new }.freeze

      Replacement = Data.define(:part, :plugin, :serial, :with)

      def initialize(watch)
        @watch = watch
        @replacements = {} #: Hash[Symbol, Array[Replacement]]
        @serial = 0
      end

      # Replaces +part+ with +with+, written for contract +version+. The one
      # registered last is on top. Returns what takes it away again.
      def replace(part, plugin:, version:, with:)
        contract = CONTRACTS[part]
        raise ArgumentError, "#{part} cannot be replaced: use #{CONTRACTS.keys.join(", ")}" unless contract
        unless version == contract.version
          raise ArgumentError, "#{part} is at contract version #{contract.version}; " \
                               "the plugin is written for #{version}"
        end

        replacement = Replacement.new(part: part, plugin: plugin, serial: @serial += 1, with: with)
        @replacements[part] = [*@replacements.fetch(part) { [] }, replacement].freeze
        -> { @replacements[part] = @replacements.fetch(part) { [] }.reject { |r| r.equal?(replacement) }.freeze }
      end

      # What the part on top draws of +given+, else what the one below does, in
      # the end the built-in one.
      def draw(part, given)
        each_live(part) do |replacement|
          fine, drawn = @watch.run(replacement.plugin, part, LIMIT) { replacement.with.draw(given) }
          next unless fine

          problem = problem(part, drawn, given)
          return Drawn.new(rows: drawn.rows.map { |row| Runs.clean(row) }.freeze, cursor: drawn.cursor) unless problem

          @watch.failed(replacement.plugin, part, problem, off: true)
        end
        BUILT_IN.fetch(part).draw(given)
      end

      # What the replaced input box makes of a key bound to +actions+. :pass
      # leaves it to the program, which also has every key of a question and of
      # the actions the contract keeps.
      def press(name, modifiers, given, actions:, question:)
        return :pass if question || actions.intersect?(CONTRACTS.fetch(:input_box).passes)

        each_live(:input_box) do |replacement|
          next unless replacement.with.respond_to?(:key)

          fine, answer = @watch.run(replacement.plugin, :input_box, LIMIT) do
            replacement.with.key(name, modifiers, given)
          end
          next unless fine
          return answer if answer?(answer)

          @watch.failed(replacement.plugin, :input_box, "answered a key with #{answer.inspect[0, 40]}", off: true)
        end
        :pass
      end

      # Whether something stands in for the built-in +part+.
      def replaced?(part) = @replacements.fetch(part) { [] }.any? { |one| !@watch.off?(one.plugin, part) }

      # Every replacement as [part, plugin, 0].
      def who = @replacements.values.flat_map { |list| list.map { |r| [r.part, r.plugin, 0] } }

      private

      def each_live(part, &block)
        @replacements.fetch(part) { [] }.reverse_each.reject { |r| @watch.off?(r.plugin, part) }.each(&block)
      end

      def problem(part, drawn, given)
        return "answered #{drawn.class}, not a drawing" unless drawn.is_a?(Drawn)

        wrong = Runs.problem(drawn.rows, given.width, part == :status_line ? 1 : given.height)
        return wrong if wrong || !CONTRACTS.fetch(part).cursor

        column, row = drawn.cursor
        "gave no cursor inside its rows" unless column.is_a?(Integer) && row.is_a?(Integer) &&
                                                (0..given.width).cover?(column) && (0...drawn.rows.size).cover?(row)
      end

      def answer?(answer)
        return true if %i[pass handled].include?(answer)

        answer.is_a?(Array) && answer.size == 2 && %i[submit replace_text].include?(answer.first) &&
          answer.last.is_a?(String)
      end
    end
  end
end
