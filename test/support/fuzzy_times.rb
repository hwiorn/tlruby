# frozen_string_literal: true

# Prints, as JSON, the CPU milliseconds that searching 1,000 items of 200
# characters takes at each key: queries of up to five words typed out and deleted
# again, the first key with the making of the search, each query given whole, and
# the key that corrects a wrong first word, after which the later words have to be
# scored on many more items. Each row is the kind of key, the query as it then is
# and the median of seven runs. The test runs it in a process of its own, without
# the runtime type check, whose cost is not the program's.

require "json"
require "tlruby/fuzzy"

random = Random.new(1)
words = %w[git commit the test server error session render file update config review branch merge a
           gpt-5.2-codex 52 v2 테스트를 고쳐 줘 메시지 확인 서버 오류 설정]
items = Array.new(1000) do
  text = +""
  text << words.sample(random: random) << " " while text.length < 200
  text[0, 200]
end
queries = ["commit server", "git commit server", "commit server test error", "the error session render file",
           "테스트를 고쳐 줘 확인", "codex52 review 서버", "52codex file update", "e a r s t", "gts zzzz", "err12"]

def cpu_milliseconds
  started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  yield
  (Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started) * 1000
end

def median(values) = values.sort[values.size / 2]

rows = queries.flat_map do |query|
  typed = (1..query.length).map { |length| query[0, length] }
  keys = typed + typed.reverse.drop(1) + [""]
  runs = Array.new(7) do
    search = nil
    keys.map do |text|
      cpu_milliseconds do
        search ||= TLRuby::Fuzzy::Search.new(items, &:itself)
        search.filter(text)
      end
    end
  end
  whole = Array.new(7) { cpu_milliseconds { TLRuby::Fuzzy::Search.new(items, &:itself).filter(query) } }
  timed = keys.each_with_index.map do |text, place|
    kind = if place.zero?
             "cold"
           else
             place < typed.size ? "typed" : "deleted"
           end
    [kind, text, median(runs.map { |run| run[place] })]
  end
  timed << ["pasted", query, median(whole)]
  next timed unless query.include?(" ")

  corrected = Array.new(7) do
    search = TLRuby::Fuzzy::Search.new(items, &:itself)
    wrong = "qqq#{query}"
    (1..wrong.length).each { |length| search.filter(wrong[0, length]) }
    cpu_milliseconds { search.filter(query) }
  end
  timed << ["corrected", query, median(corrected)]
end
puts JSON.generate(rows)
