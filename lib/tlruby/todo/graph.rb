# frozen_string_literal: true

require_relative "../agent/budget"
require_relative "../agent/children"

module TLRuby
  module Todo
    # Dependency-validated task graph executed through root-owned Agent::Children
    # with independent post-slot verification and transitive replan invalidation.
    class Graph
      class InvalidGraph < StandardError; end

      class Node
        # @dynamic id, title, depends_on, verify
        attr_reader :id, :title, :depends_on, :verify

        def initialize(id:, title:, depends_on: [], verify: nil)
          @id = id
          @title = title
          @depends_on = depends_on.dup.freeze
          @verify = verify
        end
      end

      RunResult = Data.define(:state, :statuses)

      def self.validate(nodes)
        by_id = {} #: Hash[String, Node]
        nodes.each do |node|
          raise InvalidGraph, "empty node id" if node.id.strip.empty?
          raise InvalidGraph, "duplicate node id: #{node.id}" if by_id.key?(node.id)

          by_id[node.id] = node
        end

        by_id.each_value do |node|
          node.depends_on.each do |dep|
            raise InvalidGraph, "self-dependency on #{node.id}" if dep == node.id
            raise InvalidGraph, "missing dependency #{dep} for #{node.id}" unless by_id.key?(dep)
          end
        end

        color = {} #: Hash[String, Integer]
        by_id.each_key { |id| visit_node(id, by_id, color) if color[id].nil? }
      end

      def self.visit_node(id, by_id, color)
        color[id] = 1
        by_id.fetch(id).depends_on.each do |dep|
          state = color[dep]
          raise InvalidGraph, "cycle detected involving #{id} -> #{dep}" if state == 1
          visit_node(dep, by_id, color) if state.nil?
        end
        color[id] = 2
      end

      def initialize(budget:, children:, parent_session_id:, generation:, nodes:)
        self.class.validate(nodes)
        @budget = budget
        @children = children
        @parent_session_id = parent_session_id
        @generation = generation
        @lock = Mutex.new
        @nodes = {} #: Hash[String, Node]
        @order = [] #: Array[String]
        @statuses = {} #: Hash[String, Symbol]
        @incarnations = {} #: Hash[String, Integer]
        @turn = 0
        nodes.each do |n|
          @nodes[n.id] = n
          @order << n.id
          @statuses[n.id] = :pending
          @incarnations[n.id] = 1
        end
      end

      def status_of(id) = @lock.synchronize { @statuses[id] }
      def incarnation_of(id) = @lock.synchronize { @incarnations.fetch(id, 0) }

      def replan(candidate_nodes)
        self.class.validate(candidate_nodes)
        @lock.synchronize do
          old_map = @nodes.dup
          new_map = {} #: Hash[String, Node]
          candidate_nodes.each { |n| new_map[n.id] = n }

          changed = [] #: Array[String]
          new_map.each do |id, node|
            prev = old_map[id]
            if prev.nil? || prev.title != node.title || prev.depends_on != node.depends_on || prev.verify != node.verify
              changed << id
            end
          end
          old_map.each_key { |id| changed << id unless new_map.key?(id) }

          affected = transitive_dependents(changed, old_map, new_map)
          @nodes = new_map
          @order = candidate_nodes.map(&:id)

          invalidated = [] #: Array[String]
          @order.each do |id|
            if affected.include?(id) || !@statuses.key?(id)
              @statuses[id] = :pending
              @incarnations[id] = (@incarnations[id] || 0) + 1
              invalidated << id
            end
          end
          @statuses.keys.each { |id| @statuses.delete(id) unless new_map.key?(id) }
          invalidated
        end
      end

      def run(worker:, verifier:)
        loop do
          batch = @lock.synchronize { ready_nodes }
          break if batch.empty?

          @turn += 1
          turn_num = @turn
          tickets_with_nodes = batch.map.with_index do |node, idx|
            inc = incarnation_of(node.id)
            @lock.synchronize { @statuses[node.id] = :running }
            ticket = @children.submit(
              assignment: node.title,
              parent_session_id: @parent_session_id,
              generation: @generation,
              turn: turn_num,
              call_ordinal: idx,
              caller_id: "graph-#{node.id}-v#{inc}",
              runner: ->(t) { worker.call(node, t) }
            )
            [node, inc, ticket]
          end

          outcomes = tickets_with_nodes.map do |pair|
            node, inc, ticket = pair
            out = @children.await(ticket)
            [node, inc, out]
          end

          outcomes.each do |triple|
            node, inc, out = triple
            next unless incarnation_of(node.id) == inc

            if out.success? && verifier.call(node, out)
              @lock.synchronize { @statuses[node.id] = :verified if @incarnations[node.id] == inc }
            else
              @lock.synchronize { @statuses[node.id] = :failed if @incarnations[node.id] == inc }
            end
          end
        end

        snapshot = @lock.synchronize { @statuses.dup }
        overall = if snapshot.values.all? { |s| s == :verified }
                    :completed
                  elsif snapshot.values.any? { |s| s == :failed }
                    :failed
                  else
                    :blocked
                  end
        RunResult.new(state: overall, statuses: snapshot)
      end

      private

      def ready_nodes
        @order.filter_map do |id|
          next unless @statuses[id] == :pending

          node = @nodes.fetch(id)
          node if node.depends_on.all? { |dep| @statuses[dep] == :verified }
        end
      end

      def transitive_dependents(seeds, old_map, new_map)
        dependents = {} #: Hash[String, Array[String]]
        [old_map, new_map].each do |map|
          map.each_value do |node|
            node.depends_on.each do |dep|
              list = dependents[dep] ||= []
              list << node.id
            end
          end
        end

        seen = {} #: Hash[String, bool]
        queue = seeds.dup
        queue.each { |id| seen[id] = true }
        while (current = queue.shift)
          (dependents[current] || []).each do |child_id|
            next if seen[child_id]

            seen[child_id] = true
            queue << child_id
          end
        end
        seen.keys
      end
    end
  end
end
