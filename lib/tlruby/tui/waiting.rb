# frozen_string_literal: true

require_relative "../llm/message"
require_relative "../skill_call"

module TLRuby
  module TUI
    # What was typed or given to be sent and has not been: the messages of the
    # command line, what is on its way, what steers the run that goes on, what
    # follows it, and the marked text each was typed as. Nothing else holds or
    # drops any of it, so that every way out of a run takes all of it back from
    # here.
    class Waiting
      STEERING = "◈ Queued"
      FOLLOW_UP = "◇ Queued (next)"

      # The text of +content+, or +content+ when it is one.
      def self.words(content)
        return content if content.is_a?(String)

        content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join
      end

      # What is on its way and has no record yet.
      # @dynamic going
      attr_reader :going

      # The marked text of +content+ where there is one, which stays known.
      def typed(content) = @marks[content] || content

      # +content+ is taken back by who asks: nothing else gives it back then.
      def withdraw(content)
        @going = nil if @going.equal?(content)
        @marks.delete(content)
      end

      def initialize
        @held = nil #: Array[Array[String | Paste::found]]?
        # What is sent in turn, before any follow-up.
        @lined = [] #: Array[Array[LLM::Text | LLM::Image]]
        # What is on its way and has no record yet.
        @going = nil #: (String | Array[LLM::Text | LLM::Image])?
        # What the loop was given to steer the run with and has no record yet,
        # with the marked text it was typed as.
        @steering = [] #: Array[[Array[LLM::Text | LLM::Image], String]]
        # Each the marked text, or the content a hook has read already.
        @follow_ups = [] #: Array[String | Array[LLM::Text | LLM::Image]]
        marks = {} #: Hash[Array[LLM::Text | LLM::Image], String]
        @marks = marks.compare_by_identity
        steering_refs = {} #: Hash[Array[LLM::Text | LLM::Image], [String, Integer]]
        @steering_refs = steering_refs.compare_by_identity
        lined_refs = {} #: Hash[Array[LLM::Text | LLM::Image], [String, Integer]]
        @lined_refs = lined_refs.compare_by_identity
        @follow_up_refs = [] #: Array[[String, Integer]?]
      end

      # Keeps the messages of the command line while the session they go to is
      # still to be chosen.
      def hold(prompts) = @held = prompts

      def held? = !@held.nil?

      def release
        prompts = @held || []
        @held = nil
        prompts
      end

      # +content+ was made of the text +marked+.
      def mark(content, marked) = @marks[content] = marked

      def unmark(content) = @marks.delete(content)

      def line_up(contents) = @lined.concat(contents)

      def next_lined
        item = @lined.shift
        go(item)
        item
      end

      def follow(waiting, queue_op_id: nil, queue_seq: nil)
        @follow_ups << waiting
        @follow_up_refs << (queue_op_id && queue_seq ? [queue_op_id, queue_seq] : nil)
      end

      def next_follow_up
        item = @follow_ups.shift
        ref = @follow_up_refs.shift
        @last_follow_up_ref = ref
        go(item)
        item
      end

      def take_last_follow_up_ref
        ref = @last_follow_up_ref
        @last_follow_up_ref = nil
        ref
      end

      def take_lined_ref(content)
        return nil unless content.is_a?(Array)

        @lined_refs.delete(content)
      end

      # +content+ is what is on its way now, nil when nothing of it is left to
      # send. An empty one adds no message.
      def go(content)
        @going = (content unless content.nil? || content.empty?)
      end

      def steer(agent, content, marked, origin: nil, prompt_source: nil, queue_op_id: nil, queue_seq: nil)
        @steering << [content, marked]
        @steering_refs[content] = [queue_op_id, queue_seq] if queue_op_id && queue_seq
        agent.steer(LLM::UserMessage.new(content: content, origin: origin, prompt_source: prompt_source,
                                         queue_op_id: queue_op_id, queue_seq: queue_seq))
      end

      # A record of the message of +content+ was made. A hook may have changed
      # what it holds, and then the words tell which one it was.
      # True only for steering that has actually reached the loop.
      def sent(content)
        at = @steering.index { |held, _| held.equal?(content) }
        if @going.equal?(content) || (!at && @going)
          @going = nil
          return false
        end

        at ||= @steering.index { |held, _| Waiting.words(held) == Waiting.words(content) }
        return false unless at

        deleted = @steering.delete_at(at)
        @steering_refs.delete(deleted[0]) if deleted
        true
      end

      # Whether anything is still to be sent after the run.
      def pending? = !@lined.empty? || !@follow_ups.empty?

      # Whether any queued steering or follow-up messages wait to be sent.
      def queued? = !@steering.empty? || !@follow_ups.empty?

      # What the loop was given and no request has carried goes next.
      def requeue(agent) = @lined.unshift(*untaken(agent))

      # The same after what is lined up already.
      def line_after(agent) = @lined.concat(untaken(agent))

      # Returns both the dequeued items and their exact [queue_op_id, queue_seq]
      # occurrence refs in the same order so dequeue entries match enqueue 1:1.
      def take_queued_with_refs(agent)
        steering_items, steering_refs = if agent
                                          items = [] #: Array[Array[LLM::Text | LLM::Image]]
                                          refs = [] #: Array[[String, Integer]?]
                                          agent.unqueue.each do |message|
                                            content = message.content #: Array[LLM::Text | LLM::Image]
                                            at = @steering.index { |held, _| held.equal?(content) }
                                            @steering.delete_at(at) if at
                                            ref = @steering_refs.delete(content) #: [String, Integer]?
                                            if ref.nil? && message.is_a?(LLM::UserMessage)
                                              op_id = message.queue_op_id
                                              seq = message.queue_seq
                                              if op_id && seq
                                                pair = [op_id, seq] #: [String, Integer]
                                                ref = pair
                                              end
                                            end
                                            items << content
                                            refs << ref
                                          end
                                          [items, refs]
                                        else
                                          entries = (@steering.slice!(0, @steering.size) || []).map(&:first)
                                          [entries, entries.map { |content| @steering_refs.delete(content) }]
                                        end
        follow_items = @follow_ups.slice!(0, @follow_ups.size) || []
        follow_refs = @follow_up_refs.slice!(0, @follow_up_refs.size) || []
        all_items = [*steering_items, *follow_items].map { as_typed(_1) }
        all_refs = [*steering_refs, *follow_refs]
        [all_items, all_refs]
      end

      # Takes back what was queued while a run was going: what steers it and no
      # request has carried, and what follows it.
      def take_queued(agent)
        take_queued_with_refs(agent).first
      end

      # Takes back everything that has no record, in the order it would have
      # been sent.
      def take_all(agent)
        agent&.unqueue
        first = [@going, *@steering.map(&:first)].compact
        @going = nil
        @steering.clear
        @steering_refs.clear
        @lined_refs.clear
        @follow_up_refs.clear
        @last_follow_up_ref = nil
        [*first, *@lined.slice!(0, @lined.size), *@follow_ups.slice!(0, @follow_ups.size)].map { as_typed(_1) }
      end

      # The marked text of +content+ where there is one, to go back to the box.
      def as_typed(content) = @marks.delete(content) || content

      # What the screen says waits, as the label and the marked text of each.
      def rows
        said = [] #: Array[[String, String]]
        @steering.each { |_, marked| said << [STEERING, marked] }
        @follow_ups.each { said << [FOLLOW_UP, @marks[_1] || Waiting.words(_1)] }
        said.map { |label, text| [label, SkillCall.read(text)&.line || text] }
      end

      # A run is over: what was sent is done with.
      def settle
        @going = nil
        @steering.clear
        @steering_refs.clear
        @lined_refs.clear
        @follow_up_refs.clear
        @last_follow_up_ref = nil
        @marks.clear
      end

      private

      def untaken(agent)
        agent.unqueue.each do |message|
          content = message.content #: Array[LLM::Text | LLM::Image]
          if message.is_a?(LLM::UserMessage) && message.queue_op_id && message.queue_seq
            @lined_refs[content] = [message.queue_op_id, message.queue_seq]
          elsif (ref = @steering_refs.delete(content))
            @lined_refs[content] = ref
          end
        end
        left = @steering.map(&:first)
        left.each do |content|
          ref = @steering_refs.delete(content)
          @lined_refs[content] = ref if ref
        end
        @steering.clear
        left
      end
    end
  end
end
