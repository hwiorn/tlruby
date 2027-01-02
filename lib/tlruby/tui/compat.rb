# frozen_string_literal: true

require "ratatui"

module TLRuby
  module TUI
    # Runtime capability probes for ratatui-rb 0.6.0 core features and optional
    # extension gems, keeping tlruby compatible with 0.5.1 until 0.6.0 ships.
    module Compat
      # @dynamic self.native_mouse_motion?, self.version_at_least?, self.synchronized_draw?, self.frame_cells?
      # @dynamic self.cell_diff_metadata?, self.scrollbar_widget?, self.table_widget?, self.available_extensions
      # @dynamic self.summary
      EXTENSION_GEMS = {
        spinner: ["ratatui/spinner", "Ratatui::Spinner"].freeze,
        textarea: ["ratatui/textarea", "Ratatui::TextArea"].freeze,
        tui_widgets: ["ratatui/tui_widgets", "Ratatui::Widgets::TuiWidgets"].freeze,
        interact: ["ratatui/interact", "Ratatui::Interact"].freeze,
        tachyonfx: ["ratatui/tachyonfx", "Ratatui::Tachyonfx"].freeze,
        image: ["ratatui/image", "Ratatui::Image"].freeze
      }.freeze

      module_function

      def native_mouse_motion?(terminal = nil)
        return terminal.respond_to?(:enable_mouse) if terminal

        Ratatui::Terminal.method_defined?(:enable_mouse)
      end

      def version_at_least?(target)
        return false unless defined?(Ratatui::VERSION)

        Gem::Version.new(Ratatui::VERSION.to_s) >= Gem::Version.new(target)
      rescue ArgumentError
        false
      end

      def synchronized_draw?
        return true if version_at_least?("0.5.1")

        Ratatui::Terminal.instance_method(:draw).parameters.any? { |_, name| name == :synchronized }
      rescue NameError
        false
      end

      def frame_cells?
        Ratatui::Frame.method_defined?(:set_cell) && Ratatui::Frame.method_defined?(:set_string)
      end

      def cell_diff_metadata?
        Ratatui::Cell.method_defined?(:with_diff_option)
      end

      def scrollbar_widget?
        defined?(Ratatui::Widgets::Scrollbar) == "constant" &&
          defined?(Ratatui::Widgets::ScrollbarState) == "constant"
      end

      def table_widget?
        defined?(Ratatui::Widgets::Table) == "constant" &&
          defined?(Ratatui::Widgets::TableState) == "constant"
      end

      def available_extensions
        @available_extensions ||= EXTENSION_GEMS.transform_values do |spec|
          req_path = spec.fetch(0)
          const_name = spec.fetch(1)
          unless Object.const_defined?(const_name)
            begin
              require req_path
            rescue LoadError
              next false
            end
          end
          Object.const_defined?(const_name)
        rescue NameError
          false
        end.freeze
      end

      def summary
        {
          version: defined?(Ratatui::VERSION) ? Ratatui::VERSION.to_s : "unknown",
          native_mouse_motion: native_mouse_motion?,
          synchronized_draw: synchronized_draw?,
          frame_cells: frame_cells?,
          cell_diff_metadata: cell_diff_metadata?,
          scrollbar_widget: scrollbar_widget?,
          table_widget: table_widget?,
          extensions: available_extensions
        }
      end
    end
  end
end
