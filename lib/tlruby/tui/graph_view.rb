# frozen_string_literal: true

require_relative "child_ruby"

module TLRuby
  module TUI
    # Renders immutable committed task-graph snapshots with motion + marks,
    # sanitized labels, cell clipping, static fallback and zero idle redraws.
    class GraphView
      SPIN = ["◈", "◆", "◈", "◇"].freeze

      Item = Data.define(:id, :title, :state, :depends_on)
      Snapshot = Data.define(:nodes, :visible, :paused)

      def initialize(effects_enabled: true, period: 0.3)
        @effects_enabled = effects_enabled
        @period = period.positive? ? period : 0.3
      end

      def needs_redraw?(snapshot)
        return false unless @effects_enabled && snapshot.visible && !snapshot.paused

        snapshot.nodes.any? { |n| n.state == :running }
      end

      def render(snapshot, width:, elapsed: 0.0)
        return [] unless width.positive?

        spin_idx = @effects_enabled ? ((elapsed / @period).floor % SPIN.size) : 0
        snapshot.nodes.map do |node|
          mark = case node.state
                 when :verified, :completed then "◆"
                 when :running then @effects_enabled ? SPIN.fetch(spin_idx) : "◈"
                 when :failed, :cancelled then "✕"
                 else "◇"
                 end
          deps = node.depends_on.empty? ? "" : " <- #{node.depends_on.join(",")}"
          clean_title = ChildRuby.sanitize(node.title)
          line = "#{mark} [#{ChildRuby.sanitize(node.id)}] #{clean_title}#{deps}"
          line.length > width ? line[0, width].to_s : line
        end
      end
    end
  end
end
