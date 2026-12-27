# frozen_string_literal: true

require_relative "../todo"
require_relative "controller"

module TLRuby
  module Agent
    # Asked when the model has stopped and nothing waits to be sent: does the
    # run go on because items are open? A wrong push is worse than a stop, so
    # it goes on only when all of this holds:
    #
    # - the reply ended on its own: the run was not interrupted and no limit is
    #   reached,
    # - the list was changed since the user's last prompt, so that a list left
    #   from earlier work is not taken up by the way,
    # - the reply asks the user nothing and no call of the prompt's was refused.
    #
    # Every run of pushes ends: IDLE_STOPS stops in a row without progress end
    # it as blocked, and so does the push after MOST_PUSHES. Progress is a state
    # of the list not seen before, or a successful call of another tool that was
    # not made before.
    class TodoGuard
      IDLE_STOPS = 2
      MOST_PUSHES = 25
      # How much of the end of a reply is read for a question.
      TAIL = 800
      # What the answer to a call starts with that was not approved.
      REFUSAL = "Not run:"
      # A question mark that ends a sentence, not one in an address.
      QUESTION = /[?\uFF1F](?=["'\u201D\u2019)\]*_]*(?:\s|\z))/
      ASKING = /
        \b(?:let\ me\ know|please\ (?:confirm|tell|choose|clarify|provide|advise|specify|decide|approve)|
        should\ i|shall\ i|would\ you\ like|do\ you\ want|waiting\ for\ (?:you|your)|
        before\ i\ (?:proceed|continue|go\ on)|your\ (?:call|decision|approval|confirmation|go-ahead))\b
      /ix
      ASKING_KOREAN = /
        (?:알려|말씀해|선택해|골라|정해|결정해|승인해|확인해)\s*주(?:세요|시면|십시오|시겠|실)|
        원하시|할까요|될까요|드릴까요|볼까요|갈까요|어떨까요|주시겠|기다리겠습니다
      /x

      class Decision
        # @dynamic verdict, message
        attr_reader :verdict, :message

        def initialize(verdict, message = nil)
          @verdict = verdict
          @message = message
        end
      end

      # @dynamic board, blocked
      attr_reader :board, :blocked

      # +on+ false keeps the list and its news but never goes on.
      def initialize(board, on: true)
        @board = board
        @on = on
        prompted
      end

      # To be called for every message of the user's. One that comes +midway+,
      # into a run at work on the list, leaves it at work: the run goes on after
      # the model has answered, unless it paused the list.
      def prompted(midway: false)
        @midway = midway && board.revision != @revision
        @revision = @midway ? -1 : board.revision
        @idle = 0
        @pushes = 0
        @done_before = {} #: Hash[[String, Hash[String, LLM::json]], bool]
        @lists = { board.list.signature => true }
        @worked = false
        @refused = false
        @blocked = false
      end

      # For a session opened again whose list changed since its last prompt: the
      # run that goes on may push as the run before it could, and the change
      # still counts as progress.
      def resumed
        @revision = -1
        @lists.clear
      end

      # The calls of a turn.
      def observe(calls)
        calls.each do |call|
          if call.error
            @refused = true if call.output.start_with?(REFUSAL)
          elsif call.name != "todo" && !@done_before.key?([call.name, call.arguments])
            @done_before[[call.name, call.arguments]] = true
            @worked = true
          end
        end
      end

      # What the user changed, to be sent with the next request.
      def news = board.news

      # +refused+ is what the controller's admit answers, when a limit is
      # reached.
      def after(reply, cancelled: false, refused: nil)
        return stay(:cancelled, "the run was interrupted") if cancelled || reply.stop_reason == "aborted"
        return stay(:done, "no to-do item is open") if board.list.open.empty?

        paused = board.list.paused
        return stay(:done, "the to-do list is paused: #{paused}") if paused
        return Decision.new(refused) if refused

        why = quiet(reply)
        return stay(:done, why) if why

        @idle = moved? ? 0 : @idle + 1
        return stuck("the model stopped #{IDLE_STOPS} times without progress") if @idle >= IDLE_STOPS
        return stuck("the run went on #{MOST_PUSHES} times") if @pushes >= MOST_PUSHES

        push
      end

      # Whether the reply ends by asking the user for something.
      def asked?(reply) = TodoGuard.asked?(reply)

      def self.asked?(reply)
        said = reply.content.filter_map { |block| block.text if block.is_a?(LLM::Text) }.join("\n")
        prose = said.gsub(/```.*?(?:```|\z)/m, " ").gsub(/`[^`\n]*`/, " ").strip
        tail = prose[-TAIL..] || prose
        tail.match?(QUESTION) || tail.match?(ASKING) || tail.match?(ASKING_KOREAN)
      end

      private

      def stay(kind, reason) = Decision.new(Verdict.new(kind, reason))

      # Why the run is not pushed although items are open, nil when it may be.
      def quiet(reply)
        return "going on with the to-do list is off" unless @on
        return "the reply did not end on its own" unless reply.stop_reason == "stop"
        return "a tool call was not approved" if @refused
        return "the model asked the user" if asked?(reply)

        "the to-do list was not changed since the last prompt" if board.revision == @revision
      end

      def moved?
        state = board.list.signature
        fresh = !@lists.key?(state)
        @lists[state] = true
        worked = @worked
        @worked = false
        fresh || worked
      end

      def stuck(why)
        @blocked = true
        open = board.list.open
        named = open.first(5).map { |item| "##{item.id} #{item.text[0, 40]}" }
        named << "and #{open.size - 5} more" if open.size > 5
        stay(:blocked, "the to-do list is stuck: #{why}; still open: #{named.join(', ')}")
      end

      def push
        @pushes += 1
        open = board.list.open
        lines = [
          "The to-do list is not finished. Open items:", *TLRuby::Todo.lines(open, most: TLRuby::Todo::NAMED),
          "Go on with them and keep the list up to date with the todo tool. " \
          "Mark an item you will not do as cancelled.",
          "If you cannot go on without the user, ask and stop."
        ]
        lines << "If the user told you to stop, send the list with \"paused\" and stop." if @midway
        message = TLRuby::Todo::Notice.about(*lines)
        count = open.size == 1 ? "1 to-do item is" : "#{open.size} to-do items are"
        Decision.new(Verdict.new(:continue, "going on: #{count} open"), message)
      end
    end
  end
end
