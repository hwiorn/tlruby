# frozen_string_literal: true

# The same mixed Korean and English lines every time, varied enough that they
# compress no better than a real conversation.
class ConversationLines
  WORDS = %w[
    the agent reads a file and writes the patch before tests run again request
    response error retry session cursor buffer widget frame layout token model
    tool output bash grep edit search status input screen terminal color
    대화를 저장하고 다시 읽는다 함수가 값을 돌려준다 오류가 나면 다시 시도한다
    화면에 줄을 그린다 검색 결과를 보여준다 파일을 고치고 시험을 돌린다 너비가 바뀌면
  ].freeze

  def initialize(seed = 7)
    @random = Random.new(seed)
  end

  def line(number)
    words = Array.new(4 + @random.rand(12)) { WORDS[@random.rand(WORDS.size)] }
    words.insert(@random.rand(words.size), "id_#{@random.rand(1 << 24).to_s(16)}") if (number % 3).zero?
    "#{number} #{words.join(" ")}"
  end
end
