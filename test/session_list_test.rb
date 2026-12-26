# frozen_string_literal: true

require "test_helper"
require "support/session_records"
require "tlruby/key_mask"
require "tlruby/session/list"

class SessionListTest < Minitest::Test
  include SessionRecords

  def setup
    @folder = Dir.mktmpdir("tlruby-list")
  end

  def teardown
    FileUtils.remove_entry(@folder)
  end

  def only = TLRuby::Session::List.new(@folder).all.fetch(0)

  def write(*records) = write_records(File.join(@folder, "s.jsonl"), head("s1"), *records)

  def test_a_session_is_told_by_its_header_first_message_and_count
    write(record("model_change", "m1", nil, provider: "anthropic", modelId: "x"),
          spoken("a0", "m1", "assistant", words("unasked")), spoken("u1", "a0", "user", words("first\n\tquestion")),
          spoken("u2", "u1", "user", words("second")))

    assert_equal ["s1", "/work", nil, "first question", 3],
                 [only.id, only.cwd, only.name, only.first_message, only.messages]
    assert_equal "first question", only.title
  end

  def test_the_first_message_may_be_plain_text_or_follow_one_of_pictures_alone
    write(spoken("u1", nil, "user", [{ "type" => "image", "data" => "aGk=", "mimeType" => "image/png" }]),
          spoken("u2", "u1", "user", "plain text"))

    assert_equal "plain text", only.first_message
  end

  def test_the_newest_name_counts_and_an_empty_one_takes_it_away
    write(spoken("u1", nil, "user", words("q")), record("session_info", "n1", "u1", name: "old"),
          record("session_info", "n2", "n1", name: "new"))

    assert_equal "new", only.title
    File.write(File.join(@folder, "s.jsonl"), "#{JSON.generate(record("session_info", "n3", "n2", name: " "))}\n",
               mode: "a")

    assert_nil only.name
    assert_equal "q", only.title
  end

  def test_a_name_written_only_in_part_leaves_the_one_before_it
    path = write(spoken("u1", nil, "user", words("q")), record("session_info", "n1", "u1", name: "kept"))
    File.write(path, "{\"type\":\"session_info\",\"name\":\"cu", mode: "a")

    assert_equal "kept", only.name
  end

  # As the details of a session count: a shell line is no message of the talk.
  def test_a_shell_line_is_not_counted_as_a_message
    write(spoken("u1", nil, "user", words("first")),
          record("message", "b1", "u1", message: { "role" => "bashExecution", "command" => "ls", "output" => "a" }),
          spoken("u2", "b1", "user", words("what is \"role\":\"bashExecution\"?")),
          record("message", "c1", "u2", message: { "role" => "assistant", "content" =>
                 [{ "type" => "toolCall", "arguments" => { "role" => "bashExecution" } }] }))

    assert_equal 3, only.messages
  end

  def test_a_session_without_a_message_has_no_title_of_its_own
    write(record("model_change", "m1", nil, provider: "a", modelId: "b"))

    assert_equal ["(no messages)", 0], [only.title, only.messages]
  end

  def test_a_long_first_message_is_cut
    write(spoken("u1", nil, "user", words("가" * 5000)))

    assert_equal "가" * 200, only.first_message
  end

  # A key tlruby knows of, as one from its settings. There is one list of them
  # for the process, so each test has a value of its own.
  def known(value)
    TLRuby::KeyMask::SHARED.add(value)
    value
  end

  def test_a_known_key_is_not_shown_in_the_name_or_the_first_message
    key = known("listed-key-0123456789")
    write(spoken("u1", nil, "user", words("use #{key} please")),
          record("session_info", "n1", "u1", name: "run with #{key}"))

    assert_equal ["run with [redacted]", "use [redacted] please"], [only.name, only.first_message]
    assert_equal "run with [redacted]", only.title
  end

  def test_a_known_key_cut_in_two_by_terminal_codes_is_not_shown
    key = known("colored-key-0123456789")
    write(spoken("u1", nil, "user", words("say #{key[0, 6]}\e[31m#{key[6..]}\u0007 now")))

    assert_equal "say [redacted] now", only.first_message
  end

  def test_no_part_of_a_known_key_is_left_where_a_long_text_is_cut
    key = known("edge-key-0123456789abcdefghij")
    # The blanks are folded away, so what stands near the end of what is read
    # would come into the title.
    (770..830).step(3) do |before|
      write(spoken("u1", nil, "user", words("#{" " * before}#{key} and more")))

      refute_includes only.first_message.to_s, "edge", "#{before} characters before the key"
    end
  end

  def test_the_newest_session_comes_first
    now = Time.now
    write_talk(@folder, "old", "old", at: now - 100)
    write_talk(@folder, "new", "new", at: now)

    assert_equal %w[new old], TLRuby::Session::List.new(@folder).all.map(&:id)
  end

  def test_the_time_since_is_written_as_pi_writes_it
    now = Time.utc(2026, 1, 1)
    ages = [59, 60, 3599, 3600, 86_399, 86_400, 7 * 86_400, 29 * 86_400, 30 * 86_400, 365 * 86_400].map do |seconds|
      TLRuby::Session::List.age(now - seconds, now)
    end

    assert_equal %w[now 1m 59m 1h 23h 1d 1w 4w 1mo 1y], ages
  end
end
