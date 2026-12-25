# frozen_string_literal: true

require_relative "../../tui/runs"
require_relative "colors"
require_relative "paint"

module TLRuby
  module Mods
    class StatusArea
      # What the rows of the status area say, and what gives way when the
      # screen is narrow. Functions of their arguments.
      module Rows
        # What there is to show. What is not known is nil, +windows+ empty.
        Facts = Data.define(:profile, :model, :branch, :context_tokens, :context_window, :cache_hit, :cost, :windows,
                            :now)

        # What gives way, the least important first. A limit or a context that
        # runs low is not given up, and the profile's name never is. Last, the
        # gap after the words of what runs closes by a cell: the program leaves
        # them all of the row but the profile and three cells.
        DROP = %i[cache long_bar tokens lines bar short_branch reset other_windows cost branch model window
                  context gap].freeze
        # The items that are blocks of the ribbon, in the order they stand.
        RIBBON = %i[cost limits cache].freeze
        # From this share of a limit or of the context on, it is said to run
        # low.
        LOW = 80
        LONG_BAR = 16
        SHORT_BAR = 10
        LONG_BRANCH = 32
        SHORT_BRANCH = 16

        # +lead+, the runs of what is running, and +items+ of +facts+ as one row
        # of at most +width+ cells, with blocks where the terminal is +coloured+
        # and +words+ where the marks would be.
        def self.fit(lead, items, facts, width, coloured:, words:)
          paint = Paint.new(coloured:, words:)
          dropped = [] #: Array[Symbol]
          row = compose(lead, items, facts, dropped, paint)
          DROP.each do |step|
            break if TUI::Runs.cells(row) <= width

            dropped << step
            row = compose(lead, items, facts, dropped, paint)
          end
          TUI::Cells.cut(row, 0...width)
        end

        # Text of a file, a branch or a header, with nothing that a terminal
        # obeys or that turns the reading around.
        def self.shown(text) = text.gsub(/[\p{Cc}\p{Bidi_Control}]/, "")

        def self.compose(lead, items, facts, dropped, paint)
          groups = (items - RIBBON).map { group(it, facts, dropped, paint) }.reject(&:empty?)
          blocks = (items & RIBBON).flat_map { blocks(it, facts, dropped, paint) }
          groups << ribbon(blocks, paint) unless blocks.empty?
          groups.unshift(lead) unless lead.empty?
          first, *rest = groups
          return [] unless first

          row = [space, *first]
          rest.each.with_index do |group, at|
            closed = at.zero? && !lead.empty? && dropped.include?(:gap)
            row.push(space(closed ? 2 : 3), *group)
          end
          row
        end

        def self.run(said, style)
          made = [said, style] #: TUI::Runs::run
          made.freeze
        end

        def self.space(cells = 1) = run(" " * cells, :text)

        def self.group(item, facts, dropped, paint)
          case item
          when :profile then profile(facts)
          when :model then model(facts, dropped, paint)
          when :branch then branch(facts, dropped, paint)
          else context(facts, dropped, paint)
          end
        end

        def self.word(said) = run("#{said} ", :muted)

        def self.profile(facts)
          name = facts.profile
          return [] unless name

          [word("profile"), run(name, :body)]
        end

        def self.model(facts, dropped, paint)
          return [] if dropped.include?(:model)

          name, split, level = facts.model.rpartition(" · ")
          name, level = level, "" if split.empty?
          head = paint.words? ? [word("model")] : [run("◆", :ruby_strong), space]
          runs = [*head, run(name, :accent_strong)]
          runs.push(space, run(level, :muted)) unless level.empty?
          runs
        end

        def self.branch(facts, dropped, paint)
          head = facts.branch
          return [] if !head || dropped.include?(:branch)

          mark = paint.words? ? [word("branch")] : [run("⎇", :ruby), space]
          name = head.branch
          name = name ? shown(name) : "#{shown(head.commit.to_s)} (detached)"
          [*mark, run(cut(name, dropped, paint), :body), *lines(head, dropped, paint)]
        end

        def self.cut(name, dropped, paint)
          short = TUI::Cells.fit(name, dropped.include?(:short_branch) ? SHORT_BRANCH : LONG_BRANCH)
          return short if short == name || !paint.words?

          "#{short.delete_suffix("…")}~"
        end

        def self.lines(head, dropped, paint)
          return [] if dropped.include?(:lines) || (head.added.to_i.zero? && head.removed.to_i.zero?)

          minus = paint.words? ? "-" : "−"
          [space, run("+#{head.added}", :added), space, run("#{minus}#{head.removed}", :removed)]
        end

        # The bar, the share in percent and the tokens; the tokens alone when
        # the size of the context is not known.
        def self.context(facts, dropped, paint)
          tokens = facts.context_tokens or return []
          window = facts.context_window
          return unsized(tokens, dropped, paint) unless window

          share = percent(tokens, window)
          low = share >= LOW
          return [] if dropped.include?(:context) && !low

          runs = [] #: TUI::Runs::row
          runs << word("context") if paint.words?
          runs.push(*bar(share, dropped, paint, low), space) unless dropped.include?(:bar)
          runs << run("#{share}%", low ? :warning : :accent)
          runs.push(space, run("#{short(tokens)}/#{short(window)}", :muted)) unless dropped.include?(:tokens)
          runs << run(" nearly full", :warning_strong) if low
          runs
        end

        def self.unsized(tokens, dropped, paint)
          return [] if dropped.include?(:context)

          said = paint.words? ? "context #{short(tokens)}" : "#{short(tokens)} context"
          [run(said, :muted)]
        end

        def self.bar(share, dropped, paint, low)
          size = dropped.include?(:long_bar) ? SHORT_BAR : LONG_BAR
          full = (share.clamp(0, 100) * size / 100.0).round
          filled, empty = paint.words? ? %w[= -] : %w[━ ╌]
          runs = Array.new(full) { |at| run(filled, low ? :warning : Colors.shade(at, size)) }
          runs << run(empty * (size - full), :track) if full < size
          runs
        end

        # The blocks of +item+, each as [text, whether it runs low].
        def self.blocks(item, facts, dropped, paint)
          case item
          when :cost
            cost = facts.cost
            cost && !dropped.include?(:cost) ? [[format("$%.2f", cost), false]] : []
          when :cache
            hit = facts.cache_hit
            hit && !dropped.include?(:cache) ? [["cache #{(hit * 100).round}%", false]] : []
          else
            limits(facts, dropped, paint)
          end
        end

        # The blocks side by side, each in the next shade and the last shade
        # for all beyond; without colour, divided by bars.
        def self.ribbon(blocks, paint)
          unless paint.coloured?
            runs = blocks.flat_map { |text, low| [run(" | ", :text), run(text, low ? :strong : :text)] }
            return runs.drop(1)
          end

          blocks.map.with_index { |(text, low), at| run(" #{text} ", low ? :alert : Colors.block(at)) }
        end

        # The fullest first; what is not low gives way as the room does.
        def self.limits(facts, dropped, paint)
          kept = facts.windows.sort_by { -it.used }.select.with_index do |window, place|
            percent(window.used, 1) >= LOW ||
              !(dropped.include?(:window) || (place.positive? && dropped.include?(:other_windows)))
          end
          kept.map { limit(it, facts.now, dropped, paint) }
        end

        def self.limit(window, now, dropped, paint)
          used = percent(window.used, 1)
          low = used >= LOW
          said = "#{shown(window.name)} #{used}%"
          said += "#{paint.words? ? ", " : " · "}#{left(window.resets_at - now)}" unless dropped.include?(:reset)
          said += used >= 100 ? " used up" : " nearly used up" if low
          [said, low]
        end

        def self.percent(part, whole) = (part.fdiv(whole) * 100).round

        # How long +seconds+ are, the way a person says it.
        def self.left(seconds)
          whole = seconds.ceil
          return "#{whole}s" if whole < 60

          minutes = seconds.fdiv(60).ceil
          return "#{minutes / 60}h #{minutes % 60}m" if minutes < 1440

          "#{minutes / 1440}d #{(minutes % 1440) / 60}h"
        end

        # A count of tokens, as the built-in line writes it.
        def self.short(count)
          return count.to_s if count < 1000
          return format("%.1fk", count / 1000.0) if count < 10_000
          return "#{(count / 1000.0).round}k" if count < 1_000_000
          return format("%.1fM", count / 1_000_000.0) if count < 10_000_000

          "#{(count / 1_000_000.0).round}M"
        end

        private_class_method :compose, :run, :space, :group, :word, :profile, :model, :branch, :cut, :lines, :context,
                             :unsized, :bar, :blocks, :ribbon, :limits, :limit, :percent
      end
    end
  end
end
