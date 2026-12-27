# frozen_string_literal: true

module TLRuby
  module Mods
    # Opt-in lightweight sibling subagent messaging bus (DM & workspace broadcast)
    # with strict workspace isolation, payload byte cap, and bounded mailbox depth.
    class AgentMesh
      NAME = "agent-mesh"
      MAX_BODY_BYTES = 4096
      MAX_MAILBOX = 64

      class Message
        # @dynamic from, to, body, kind, seq
        attr_reader :from, :to, :body, :kind, :seq

        def initialize(from:, to:, body:, kind:, seq:)
          @from = from
          @to = to
          @body = body
          @kind = kind
          @seq = seq
        end
      end

      def initialize(enabled: false, max_body_bytes: MAX_BODY_BYTES, max_mailbox: MAX_MAILBOX)
        @enabled = enabled
        @max_body_bytes = max_body_bytes
        @max_mailbox = max_mailbox
        @mutex = Mutex.new
        @workspaces = {} #: Hash[String, String]
        @inboxes = {} #: Hash[String, Array[Message]]
        @seq = 0
        @sent_count = 0
      end

      def name = NAME

      def enabled? = @enabled

      def apply(context)
        return unless @enabled

        context.service("agent_mesh", self)
        context.on_dispose { clear! }
      end

      def register(agent_id, workspace:)
        id = agent_id.to_s
        ws = File.expand_path(workspace)
        @mutex.synchronize do
          @workspaces[id] = ws
          @inboxes[id] ||= []
        end
        true
      end

      def unregister(agent_id)
        id = agent_id.to_s
        @mutex.synchronize do
          @workspaces.delete(id)
          @inboxes.delete(id)
        end
        true
      end

      def send_dm(from:, to:, body:, workspace:)
        return { ok: false, error: "payload exceeds #{@max_body_bytes} bytes" } if body.bytesize > @max_body_bytes

        sender_ws = File.expand_path(workspace)
        @mutex.synchronize do
          target_ws = @workspaces[to.to_s]
          return { ok: false, error: "unknown or exited recipient: #{to}" } unless target_ws
          return { ok: false, error: "cross-workspace delivery refused" } unless target_ws == sender_ws

          inbox = @inboxes[to.to_s]
          return { ok: false, error: "unknown or exited recipient: #{to}" } unless inbox
          return { ok: false, error: "recipient mailbox full" } if inbox.size >= @max_mailbox

          @seq += 1
          @sent_count += 1
          inbox << Message.new(from: from.to_s, to: to.to_s, body: body, kind: :dm, seq: @seq)
          { ok: true, delivered: 1, seq: @seq }
        end
      end

      def broadcast(from:, body:, workspace:)
        return { ok: false, error: "payload exceeds #{@max_body_bytes} bytes" } if body.bytesize > @max_body_bytes

        sender_ws = File.expand_path(workspace)
        @mutex.synchronize do
          delivered = 0
          @workspaces.each do |agent_id, ws|
            next if agent_id == from.to_s || ws != sender_ws

            inbox = @inboxes[agent_id]
            next unless inbox && inbox.size < @max_mailbox

            @seq += 1
            @sent_count += 1
            inbox << Message.new(from: from.to_s, to: agent_id, body: body, kind: :broadcast, seq: @seq)
            delivered += 1
          end
          { ok: true, delivered: delivered }
        end
      end

      def drain(agent_id)
        @mutex.synchronize do
          inbox = @inboxes[agent_id.to_s]
          return [] unless inbox

          items = inbox.dup
          inbox.clear
          items
        end
      end

      def stats
        @mutex.synchronize do
          { registered: @workspaces.size, sent: @sent_count, queued: @inboxes.values.sum(&:size) }
        end
      end

      def clear!
        @mutex.synchronize do
          @workspaces.clear
          @inboxes.clear
        end
      end
    end
  end
end
