# frozen_string_literal: true

# The samples the joining rules were written against.

require_relative "wrap_samples"

module Development
  S = WrapSamples
  ITEM = "keep the old endpoint until every client has moved to the new one, which we expect by the end of " \
         "the first quarter of next year"

  SAMPLES = [
    S.joined("d-en-screen-80", [:screen, 80,
      "The cache is warmed by a small job that runs right after each deploy and requests the twenty most " \
      "popular pages, so the first visitor of the day does not pay for an empty cache."]),
    S.joined("d-en-terminal-72", [:terminal, 72,
      "If the token has expired the client asks for a new one and repeats the request once; a second " \
      "failure is reported to the caller instead of being retried forever."]),
    S.joined("d-en-words-100", [:words, 100,
      "We measured the page on a mid range phone over a slow connection and found that most of the delay " \
      "came from two fonts and an analytics script, not from our own bundle, which surprised everyone."]),
    S.joined("d-en-margin-76", [:margin, 76,
      "Both workers read from the same queue, so a message can be handled twice when the first worker is " \
      "slow to acknowledge it. Making the handler idempotent removes the problem."]),
    S.joined("d-en-selected-100", [:selected, 100,
      "I have not changed the public interface. The new parameter has a default that keeps the old " \
      "behaviour, so callers in other repositories do not need to be touched at all."]),
    S.joined("d-en-padded-64", [:padded, 64,
      "The disk filled up because debug logging had been left on after the investigation in November."]),
    S.joined("d-ko-screen-60", [:screen, 60,
      "서버를 다시 시작하면 마지막 저장 지점부터 기록을 다시 읽기 때문에 장애 직후에는 시작하는 데 시간이 조금 " \
      "더 걸릴 수 있습니다."]),
    S.joined("d-ko-words-90", [:words, 90,
      "알림이 두 번 오는 문제는 같은 이벤트를 두 곳에서 구독하고 있었기 때문이었고 한쪽 구독을 없애는 것으로 " \
      "해결했습니다. 비슷한 구독이 더 있는지도 함께 살펴보았습니다."]),
    S.joined("d-ko-terminal-74", [:terminal, 74,
      "화면이 좁을 때 표가 잘리는 현상은 열의 최소 너비를 고정해 두었기 때문이며 좁은 화면에서는 열을 접어서 " \
      "보여 주도록 바꾸는 것이 좋겠습니다."]),
    S.joined("d-ko-syllables-80", [:syllables, 80,
      "설정을 바꾼 뒤에도 이전 값이 계속 보였던 이유는 값을 처음 한 번만 읽어서 보관하고 있었기 때문입니다. " \
      "파일이 바뀌면 다시 읽도록 고쳤습니다."]),
    S.joined("d-ko-margin-68", [:margin, 68,
      "요청하신 대로 보고서의 날짜 형식을 바꾸었고 지난 분기의 보고서도 같은 형식으로 다시 만들어 공유 폴더에 " \
      "올려 두었습니다."]),
    S.joined("d-url-terminal-64", [:terminal, 64,
      "https://storage.example.com/exports/2026/12/25/finance/weekly-summary-for-all-regions.pdf?" \
      "signature=3f9a1c7e5b2d4886a0c4e9f1b7d3a5c2"]),
    S.joined("d-cmd-terminal-76", [:terminal, 76,
      "find /var/log/reports -type f -name '*.log' -mtime +30 -print0 | xargs -0 gzip --best --verbose"]),
    S.joined("d-two-paragraphs-78",
             [:screen, 78,
              "The new importer reads the file as a stream, so its memory use no longer grows with the size " \
              "of the file, and a failed row is written to a separate report."],
             [:screen, 78,
              "The old importer stays available behind a flag until the end of January, in case somebody " \
              "depends on a quirk of it that we have not noticed yet."]),
    S.joined("d-prose-and-code-70",
             [:screen, 70,
              "Add this to the settings file and restart the worker; the change is not picked up while it " \
              "is running:"],
             "```yaml\nworker:\n  concurrency: 4\n  queue: reports\n```"),
    S.joined("d-prose-and-list-90",
             [:screen, 90,
              "Before the holidays I would like to close the three small items that have been open since " \
              "the last review, because they keep coming up in every planning meeting."],
             "1. the flaky login test\n2. the missing index\n3. the outdated screenshot in the guide"),
    S.joined("d-one-break-en", [:screen, 80,
      "I will be out on Thursday afternoon, so please send anything urgent to the on-call address " \
      "instead of to me."]),
    S.joined("d-mixed-terminal-72", [:terminal, 72,
      "PostgreSQL 18에서는 비동기 입출력이 추가되어 순차 읽기가 많은 조회가 눈에 띄게 빨라졌고 vacuum 작업 " \
      "시간도 함께 줄었습니다."]),
    S.joined("d-en-screen-200", [:screen, 200,
      "The report that finance receives on Monday is built from the same tables as the dashboard, but it " \
      "is built once, at three in the morning, so a correction entered during the day shows up in the " \
      "dashboard immediately and in the report only a week later, which has caused two confused " \
      "conversations so far and will cause more unless the report says when its numbers were read."]),
    S::Sample.new(name: "d-en-bullet-item-60",
                  pasted: "- #{S.screen(ITEM, 58).join("\n  ")}", expected: "- #{ITEM}"),

    S.kept("d-keep-poem", "Roses are red,\nviolets are blue,\nthe build is broken,\nand the pager is too."),
    S.kept("d-keep-poem-long", "The morning came in quietly across the frozen reservoir,\n" \
                               "a single heron waited where the water met the stone,\n" \
                               "and all the lamps along the road went out one by one,\n" \
                               "while I stood there with my coffee, being nobody, alone."),
    S.kept("d-keep-log", "2026-12-25 09:14:02.114 INFO  [main] Application started in 4.2 seconds (JVM 5.1)\n" \
                         "2026-12-25 09:14:03.201 INFO  [http-1] GET /health returned 200 in 3 milliseconds\n" \
                         "2026-12-25 09:14:09.882 WARN  [pool-2] Connection held for more than 30 seconds"),
    S.kept("d-keep-prompt", "user@build01:~/reports$ make clean && make all VERBOSE=1 2>&1 | tee build.log\n" \
                            "user@build01:~/reports$ grep -n -i 'warning\\|error' build.log | head -n 40"),
    S.kept("d-keep-keyvalue", "name: weekly-report\nschedule: every Monday at three in the morning, local time\n" \
                              "owner: platform team\nretries: 3"),
    S.kept("d-keep-diff", "@@ -1,5 +1,5 @@\n-  timeout = 30\n+  timeout = config.fetch(:timeout, 30)\n" \
                          "   retries = 3"),
    S.kept("d-keep-json", "[\n  { \"account\": 1042, \"total\": 184223.50, \"currency\": \"KRW\", " \
                          "\"status\": \"ok\" },\n  { \"account\": 1043, \"total\": 99120.00, " \
                          "\"currency\": \"KRW\", \"status\": \"late\" }\n]"),
    S.kept("d-keep-table", "name            replicas   cpu     memory   restarts since the last deploy\n" \
                           "billing-worker  3          250m    512Mi    0\n" \
                           "report-builder  1          1000m   2Gi      2"),
    S.kept("d-keep-list", "- update the certificate before it expires at the end of the month\n" \
                          "- tell the two partners who pin it that it is going to change soon\n" \
                          "- remove the old one from the bundle a week after the switch is done"),
    S.kept("d-keep-code", "for account in accounts:\n    total = sum(line.amount for line in account.lines)\n" \
                          "    print(f\"{account.id}: {total:.2f} {account.currency}\")"),
    S.kept("d-keep-fence", "```\nThis sentence sits inside a fence and is long enough to look as if it\n" \
                           "had been cut by the screen, but it must be left exactly as it is.\n```"),
    S.kept("d-keep-continued", "rsync --archive --compress --delete --exclude '.git' --exclude 'tmp' \\\n" \
                               "  ./build/ deploy@web01.internal:/srv/reports/current/"),
    S.kept("d-keep-short", "네\n알겠습니다\n내일 오전에 다시 말씀드리겠습니다\n감사합니다"),
    S.kept("d-keep-email", "Hi Sam,\n\nThe numbers are in the shared folder.\n\nThanks,\nAlex"),
    S.kept("d-keep-one-line", "a single line of text that is quite long but has no line break in it at all, " \
                              "so there is nothing to do"),
    S.kept("d-keep-paragraphs", "Short first paragraph.\n\nShort second paragraph.\n\nShort third one."),
    S.kept("d-keep-two-sentences", "Please review the attached draft before the meeting on Wednesday.\n" \
                                   "I have marked the parts that changed."),
    S.kept("d-keep-ko-lines", "배포 전에 확인할 항목을 정리했습니다.\n데이터 백업이 끝났는지 먼저 확인합니다.\n" \
                              "그다음에 점검 안내를 올립니다."),
    S.kept("d-keep-ls", "drwxr-xr-x  5 app app 4096 Dec 25 09:14 cache\n" \
                        "drwxr-xr-x  2 app app 4096 Dec 25 09:14 output-from-the-weekly-report-builder"),
    S.kept("d-keep-headings", "# Operations handbook for the weekly finance and operations report\n" \
                              "## How the report is built and when it is sent to its readers")
  ].freeze
end
