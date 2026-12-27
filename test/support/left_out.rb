# frozen_string_literal: true

require "minitest"
require "tmpdir"
require_relative "patience"

# The tests a machine cannot run or cannot judge, by the class or module that
# defines them. Each is named in the log when something of it is left out, with
# the reason. A list here, not a line in each test, so what a runner leaves out
# is one read.
module LeftOut
  # Set on a shared runner, whose speed says nothing about tlruby.
  SWITCH = Patience::SWITCH

  # The rule for both lists: what can fail only because the machine is slow.
  # These only judge a budget of time or of the processor, or hang on keys that
  # must arrive within a fraction of a second: they do not run.
  TIMES = {
    "AbortTest" => %w[test_a_cancel_takes_at_most_100_milliseconds],
    "AgentLoopTest" => %w[test_four_200ms_tools_finish_within_400ms],
    "BackgroundTest" => %w[test_an_answering_terminal_delays_the_start_by_a_few_milliseconds],
    "CommandListTest" => %w[test_a_key_among_500_commands_takes_at_most_10_ms],
    "CompactionTest" => %w[test_finds_the_cut_in_2000_messages_within_100ms_of_cpu],
    "DiffViewTimeTest" => %w[
      test_a_diff_of_ten_thousand_lines_costs_at_most_1_ms_a_screen
      test_the_words_of_long_lines_are_marked_in_bounded_time
    ],
    "DurabilityTest" => %w[test_one_record_is_on_disk_within_five_milliseconds],
    "EditorTest" => %w[test_keys_take_at_most_10_ms_in_a_10000_line_input],
    "EffectsTest" => %w[test_the_effects_of_a_frame_cost_no_more_than_a_millisecond],
    "ExplanationTimeTest" => %w[test_a_move_through_long_descriptions_takes_at_most_16_ms],
    "FuzzyTest" => %w[test_a_thousand_long_items_filter_within_ten_milliseconds_of_cpu_a_key],
    "HangWatchTest" => %w[test_watching_while_idle_stays_under_one_percent_of_the_processor],
    "ImageTest" => %w[test_a_large_resize_does_not_stop_the_event_loop],
    "KernelTest" => %w[test_the_first_request_is_sent_within_half_a_second],
    "LineDiffTimeTest" => %w[
      test_the_patch_of_900_scattered_changes_costs_at_most_250_ms
      test_the_event_loop_has_its_turns_while_a_file_tool_computes
    ],
    "LogoTest" => %w[
      test_a_frame_costs_at_most_1_ms_of_cpu
      test_loading_the_logo_takes_at_most_20_ms
    ],
    "MouseSelectionTest" => %w[test_a_frame_while_selecting_takes_at_most_8_ms],
    "NpmPackageTest" => %w[test_a_second_run_costs_at_most_200_ms_more_than_the_gem_itself],
    "PasteTest" => %w[test_a_megabyte_paste_does_not_stop_the_screen],
    "PiHooksTest" => %w[test_an_event_without_hooks_costs_no_more_than_a_method_call],
    "PiImportTest" => %w[test_a_thousand_sessions_are_counted_within_the_budget],
    "ScrollbackSearchTest" => %w[test_a_search_of_100_000_lines_takes_at_most_500_ms],
    "ScrollbackTest" => %w[test_one_page_takes_at_most_16_ms],
    "SessionDetailsTest" => %w[test_the_details_of_a_10mb_session_show_within_500ms_without_holding_up_the_screen],
    "SkillsWindowTest" => %w[test_a_key_in_a_list_of_500_skills_takes_at_most_16_milliseconds],
    "SlotsTest" => %w[
      test_a_draw_that_only_waits_for_a_busy_machine_is_not_slow
      test_a_frame_with_five_places_filled_takes_at_most_8_milliseconds
    ],
    "ThemeAppTest" => %w[test_ten_thousand_rows_change_their_theme_in_time],
    "TodoTest" => %w[test_a_frame_with_100_items_stays_under_8ms],
    # The second counts the frames of two seconds; the cap itself is held on a
    # turned clock by EffectsTest and LogoTest, which run everywhere.
    "TUIEndToEndTest" => %w[test_over_ssh_no_more_than_fifteen_frames_a_second_reach_the_terminal],
    "UnwrapTest" => %w[test_handles_a_megabyte_within_a_tenth_of_a_second]
  }.freeze

  # These show behaviour too, so they run; only what they judge by the clock is
  # left out, through assert_time or speed_judged?.
  PARTS = {
    "AbortTest" => %w[
      test_a_cancel_while_tool_arguments_arrive_runs_no_tool_and_keeps_what_came
      test_a_cancel_ends_four_commands_that_run_at_once
      test_a_command_that_ignores_sigterm_is_killed_after_a_second_without_holding_the_user
      test_a_command_that_cleans_up_after_sigterm_finishes_its_clean_up
    ],
    "ACPTest" => %w[
      test_acp_cancel_and_eof_release_only_the_owned_mcp_work
      test_cancels_a_model_request_within_100ms
      test_cancels_a_running_command_within_100ms
      test_a_usage_limit_is_told_and_cancelling_the_wait_gives_it_up
      test_cancels_a_retry_wait_within_100ms
      test_cancel_while_waiting_for_approval_answers_cancelled_within_100ms
      test_a_cancel_during_judgment_ends_the_prompt_at_once
    ],
    "AnthropicTest" => %w[test_twenty_thousand_pieces_parse_within_a_second],
    "AppTest" => %w[
      test_a_frame_of_a_long_conversation_takes_at_most_8_milliseconds
      test_a_frame_with_the_status_area_takes_at_most_8_milliseconds
      test_a_key_after_a_paste_of_a_megabyte_shows_at_once
      test_two_thousand_messages_cost_little_memory_and_frame_time
      test_fast_typing_is_all_shown_while_a_burst_of_text_arrives
      test_typing_stays_quick_while_text_streams_and_a_command_prints
      test_typing_stays_quick_with_a_slow_server
      test_a_keystroke_reaches_the_screen_within_50_milliseconds
    ],
    "ArgsTest" => %w[test_help_takes_no_more_than_300_ms_and_loads_nothing_heavy],
    "BashTest" => %w[
      test_a_command_over_a_one_second_timeout_is_killed
      test_a_command_that_keeps_writing_does_not_hold_its_cancel
      test_a_chatty_command_sends_few_updates
      test_an_emergency_exit_admits_no_command_launched_after_it_began
      test_an_emergency_exit_before_the_command_is_let_go_never_runs_it
      test_an_emergency_exit_during_adoption_leaves_the_launch_able_to_finish
      test_an_emergency_exit_leaves_no_forked_but_unpublished_command_running
    ],
    "CommandHooksEndToEndTest" => %w[
      test_a_timed_out_or_cancelled_command_is_reaped_and_never_allows_the_tool
    ],
    "CompactionTest" => %w[
      test_a_cancelled_summary_leaves_the_conversation_as_it_was
      test_cancels_the_wait_before_a_retry
    ],
    "DurabilityTest" => %w[test_three_hundred_turns_survive_being_killed_at_random_moments],
    "EffectsTest" => %w[
      test_a_system_setting_that_cannot_be_read_leaves_motion_on_and_delays_nothing
      test_an_idle_screen_uses_at_most_one_percent_of_a_core
    ],
    "ErrorLogTest" => %w[test_a_large_repetitive_result_does_not_hold_up_the_log],
    "ExportOnTheScreenTest" => %w[test_ten_thousand_messages_are_written_within_5_seconds_without_holding_up_a_key],
    "GitStateTest" => %w[
      test_a_git_that_writes_without_end_is_cut_off
      test_close_kills_a_read_and_allows_no_other
    ],
    "ImageTest" => %w[test_a_cancelled_run_stops_waiting_for_the_resize],
    "InstructionsTest" => %w[
      test_no_more_than_100_files_are_imported
      test_one_hostile_file_is_scanned_within_200_ms_of_cpu
    ],
    "JsonModeTest" => %w[test_twenty_thousand_pieces_are_written_within_two_seconds],
    "JudgeTest" => %w[test_component_a_cancelled_judgment_grants_nothing_and_ends_at_once],
    "LogoTest" => %w[test_a_gem_of_the_largest_size_fits_and_costs_at_most_1_ms_a_frame],
    "OpenAICompletionsTest" => %w[test_twenty_thousand_pieces_are_processed_within_a_second],
    "OpenAIResponsesTest" => %w[test_twenty_thousand_pieces_are_processed_within_a_second],
    "PasteTest" => %w[test_ten_megabytes_are_pasted_and_sent_whole],
    "PickersTest" => %w[test_a_thousand_sessions_are_listed_within_500_ms],
    "PiHooksTest" => %w[test_an_observer_that_hangs_is_cut_off_skipped_from_then_on_and_named],
    "PopupTest" => %w[test_a_very_long_window_holds_the_frame_limit],
    "RuntimeTypeCheckTest" => %w[test_unit_tests_with_the_check_on_finish_within_five_minutes],
    "SearchCases" => %w[test_ten_thousand_files_take_at_most_two_seconds],
    "SessionSearchTest" => %w[
      test_a_pattern_that_takes_too_long_does_not_freeze_the_screen
      test_keys_and_steps_stay_short_with_a_thousand_large_sessions
    ],
    "SessionStoreTest" => %w[test_ten_thousand_entries_open_within_a_second],
    "ShellLineTest" => %w[test_escape_sequences_without_an_end_do_not_stop_the_screen],
    "SkillsTest" => %w[
      test_two_hundred_skills_load_within_200_milliseconds
      test_five_hundred_skills_load_within_300_milliseconds
    ],
    "StatusAreaTest" => %w[
      test_a_hung_git_is_killed_and_the_screen_goes_on
      test_git_is_read_apart_from_the_screen_and_a_frame_takes_under_16ms
    ],
    "TUIEndToEndTest" => %w[
      test_a_keystroke_shows_at_once_during_a_streamed_answer
      test_esc_while_a_large_image_is_read_returns_the_screen_within_the_cancel_limit
      test_esc_while_the_pipeline_resizes_an_image_returns_the_screen_within_the_cancel_limit
      test_esc_stops_the_command_and_the_conversation_goes_on
      test_keys_show_at_once_while_the_effects_move
      test_each_esc_does_one_thing_and_says_what_the_next_one_does
      test_a_held_ctrl_c_does_not_quit_on_either_kind_of_terminal
    ],
    "TypecheckTest" => %w[test_a_clean_copy_passes_within_120_seconds]
  }.freeze

  # Each reads /proc, which Linux alone has: the state of a process, the memory
  # or the files it holds.
  PROC = {
    "ACPTest" => %w[
      test_exits_quietly_and_stops_tools_when_the_app_closes_the_pipe
      test_a_terminate_signal_stops_tools_and_ends_the_program
      test_cancels_a_running_command_within_100ms
    ],
    "BashTest" => %w[
      test_a_command_over_a_one_second_timeout_is_killed
      test_what_a_command_wrote_before_it_was_cancelled_is_in_the_result
      test_cancelling_kills_the_whole_process_group
      test_stopping_the_task_kills_the_whole_process_group
      test_children_that_ignore_term_are_killed
      test_a_shell_that_ignores_term_is_killed_at_the_timeout
      test_a_quiet_background_child_does_not_hold_the_tool
      test_a_background_child_that_keeps_writing_runs_into_the_timeout
      test_memory_stays_flat_over_100_megabytes_of_output
    ],
    "ClipboardTest" => %w[
      test_a_program_is_run_without_a_terminal_and_without_a_shell
      test_output_over_the_size_limit_ends_the_program
      test_a_program_that_hangs_is_killed_with_what_it_started
      test_a_read_can_be_cancelled
      test_a_write_can_be_cancelled
    ],
    "ConfigTest" => %w[test_a_key_command_that_takes_too_long_is_ended_with_its_children],
    "ImageTest" => %w[
      test_a_huge_file_is_refused_by_read_before_it_is_read
      test_a_huge_file_attached_with_an_at_sign_is_refused_before_it_is_read_and_the_run_goes_on
      test_a_file_of_the_largest_size_is_still_made_fit
      test_a_file_that_states_no_size_is_read_no_further_than_the_limit
      test_a_huge_image_already_in_memory_is_refused_before_it_is_copied
    ],
    "PrintModeTest" => %w[
      test_ctrl_c_during_a_command_ends_its_whole_process_group
      test_processes_started_by_bash_do_not_hold_the_session
    ],
    "ShellLineTest" => %w[test_a_cancelled_command_ends_with_all_it_started]
  }.freeze

  # Uses find -printf, which the find of macOS lacks.
  GNU_FIND = { "PrintModeTest" => %w[test_session_files_can_only_be_read_by_their_owner_under_a_wide_umask] }.freeze

  # Writes to /dev/full, which stands for a disk with no room and is Linux's.
  DEV_FULL = { "WriteTest" => %w[test_reports_a_full_disk_and_keeps_the_old_file] }.freeze

  # Makes a file whose name is not UTF-8, which the file system of macOS refuses
  # (APFS answers EILSEQ).
  RAW_NAMES = {
    "InstructionsTest" => %w[test_a_rule_whose_name_is_not_text_does_not_stop_the_run],
    "PopupE2eTest" => %w[test_a_session_file_whose_name_is_not_utf_8_is_listed_and_deleted_beside_the_others],
    "SkillsTest" => %w[test_a_file_name_that_is_not_utf8_is_left_out_with_the_reason]
  }.freeze

  class << self
    # Why the test +name+ of +type+ is not run here, or nil.
    def reason(type, name, env = ENV, proc: File.directory?("/proc/self"), gnu_find: gnu_find?,
               dev_full: File.chardev?("/dev/full"), raw_names: raw_names?)
      listed = ->(list) { list.fetch(type, []).include?(name) }
      return "#{SWITCH} is set" if env[SWITCH] && listed.call(TIMES)
      return "this system has no /proc" if !proc && listed.call(PROC)
      return "find here is not GNU find" if !gnu_find && listed.call(GNU_FIND)

      return "this system has no /dev/full" if !dev_full && listed.call(DEV_FULL)

      "no file name here can hold bytes that are not UTF-8" if !raw_names && listed.call(RAW_NAMES)
    end

    private

    def gnu_find?
      return @gnu_find if defined?(@gnu_find)

      @gnu_find = system("find", "--version", out: File::NULL, err: File::NULL) == true
    end

    def raw_names?
      return @raw_names if defined?(@raw_names)

      @raw_names = Dir.mktmpdir("tlruby-name") do |folder|
        File.write(File.join(folder.b, "\xFF".b), "")
        true
      rescue Errno::EILSEQ
        false
      end
    end
  end

  include Patience

  # After the test's own setup, so that its teardown has what it set up.
  def after_setup
    super
    why = LeftOut.reason(self.class.instance_method(name).owner.name, name)
    return unless why

    puts "left out (#{why}): #{self.class.name}##{name}"
    skip why
  end

  # Bounds a measured time from above. Every judgement of a time goes through
  # this, through speed_judged? or through Timing#timing.
  def assert_time(took, operator, limit, message = nil)
    assert_operator(took, operator, limit, message) if speed_judged?
  end

  # Whether this run judges times; says in the log that it does not.
  def speed_judged?
    speed_guard!
    return true unless ENV[SWITCH]

    puts "left out (#{SWITCH} is set): the time judged by #{self.class.name}##{name}"
    false
  end

  # With the switch set a test of TIMES does not get this far, so one that does
  # and is not in PARTS was forgotten.
  def speed_guard!
    return unless ENV[SWITCH]
    return if PARTS.fetch(self.class.instance_method(name).owner.name, []).include?(name)

    flunk "#{self.class.name}##{name} judges a time: name it in LeftOut::TIMES, " \
          "or in LeftOut::PARTS if it shows behaviour too"
  end
end

Minitest::Test.prepend(LeftOut)
