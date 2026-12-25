# frozen_string_literal: true

# Held back: written before the joining rules and not looked at while they were
# written. Set A is run once the rules work on the development set, and may be
# tuned against afterwards; set B is run last and never tuned against.

require_relative "wrap_samples"

module HeldBack
  S = WrapSamples

  A = [
    S.joined("a-en-screen-78", [:screen, 78,
      "When the server restarts it reads the journal from the last checkpoint and replays every write that " \
      "was acknowledged but not yet flushed to the main table, which is why startup can take a while after " \
      "a crash."]),
    S.joined("a-en-terminal-100", [:terminal, 100,
      "The migration adds a nullable column first, backfills it in batches of five thousand rows, and only " \
      "then adds the constraint, so that no single statement holds a lock on the orders table for more than " \
      "a few milliseconds."]),
    S.joined("a-en-words-72", [:words, 72,
      "Thanks for the report. I could reproduce it on a fresh profile, but only when the window was narrower " \
      "than the sidebar plus the minimum width of the editor, which explains why nobody on the team had " \
      "seen it."]),
    S.joined("a-en-margin-90", [:margin, 90,
      "I looked at both call sites and the second one never passes a timeout, so the default of thirty " \
      "seconds applies there. That matches the gap you saw between the request and the retry in the trace."]),
    S.joined("a-en-selected-84", [:selected, 84,
      "The quickest fix is to build the index concurrently during the quiet hours and switch the query " \
      "over once it is valid, because rebuilding it in place would block writes for several minutes."]),
    S.joined("a-ko-screen-80", [:screen, 80,
      "이번 배포에서는 로그인 화면이 느려지는 문제를 먼저 고치고, 알림 설정 화면은 다음 주에 따로 배포하기로 " \
      "했습니다. 두 가지를 한 번에 올리면 원인을 구분하기 어렵기 때문입니다."]),
    S.joined("a-ko-margin-76", [:margin, 76,
      "설정 파일을 읽는 순서를 확인해 보니 프로젝트 설정이 사용자 설정을 덮어쓰고 있었습니다. 그래서 개인적으로 " \
      "바꾼 값이 이 저장소에서만 적용되지 않는 것처럼 보였던 것입니다."]),
    S.joined("a-ko-terminal-64", [:terminal, 64,
      "데이터베이스 연결이 끊긴 뒤에도 풀에 남아 있던 연결을 그대로 재사용하는 바람에 첫 번째 요청이 실패하고 " \
      "두 번째 요청부터 정상으로 돌아오는 현상이 생겼습니다."]),
    S.joined("a-ko-syllables-70", [:syllables, 70,
      "메모리 사용량이 계속 늘어나는 원인은 구독을 해제하지 않는 화면이 하나 있었기 때문이며 화면을 닫을 때 " \
      "정리하도록 고친 뒤에는 한 시간 동안 사용량이 일정하게 유지되었습니다."]),
    S.joined("a-url-terminal-90", [:terminal, 90,
      "See https://docs.example.com/platform/reference/configuration/environment-variables?section=" \
      "networking&version=2026-12 for the full list of settings that the proxy reads at startup."]),
    S.joined("a-cmd-terminal-80", [:terminal, 80,
      "docker run --rm -it --name report-builder -v /srv/reports:/data:ro -e REPORT_DATE=2026-12-25 " \
      "registry.example.com/tools/report-builder:4.2.1 --format pdf --output /tmp/weekly.pdf"]),
    S.joined("a-two-paragraphs-88",
             [:screen, 88,
              "The first thing to check is whether the certificate chain is complete, because several older " \
              "clients do not fetch a missing intermediate by themselves and simply refuse to connect."],
             [:screen, 88,
              "If the chain is fine, compare the clock of the machine with a time server. A clock that is " \
              "a few minutes behind makes a freshly issued certificate look as if it were not valid yet."]),
    S.joined("a-prose-and-list-80",
             [:screen, 80,
              "There are three things I would change before we merge this, and none of them should take " \
              "more than an hour as far as I can tell from reading the diff."],
             "- rename the flag\n- add a test for the empty case\n- drop the unused import"),
    S.joined("a-prose-and-code-96",
             [:screen, 96,
              "You can reproduce the failure without the whole application by calling the parser " \
              "directly with a header that ends in a bare carriage return, like this:"],
             "```ruby\nparser = HeaderParser.new\nparser.feed(\"X-Trace: abc\\r\")\nparser.finish\n```"),
    S.joined("a-one-break-en", [:terminal, 92,
      "Could you send me the export from last Friday again? The attachment in your message seems " \
      "to be an older version of the file."]),
    S.joined("a-ko-words-120", [:words, 120,
      "검색 결과가 가끔 비어 보이던 문제는 색인이 갱신되는 동안 읽기 요청이 이전 색인을 먼저 닫아 버려서 " \
      "생긴 것이었고, 새 색인을 연 다음에 이전 색인을 닫도록 순서를 바꾸어 해결했습니다. 같은 구조를 쓰는 추천 " \
      "목록에도 같은 방식을 적용할 예정입니다."]),

    S.kept("a-keep-poem-en", "The kettle hums before the light\n" \
                             "and every window holds its breath,\n" \
                             "a paper boat, a kite in flight,\n" \
                             "the garden folding into rest."),
    S.kept("a-keep-poem-ko", "바람이 먼저 문을 두드리고\n뒤따라 빗소리가 들어와 앉는다\n나는 아직 불을 켜지 않았다"),
    S.kept("a-keep-log", "2026-12-25T09:14:02Z INFO  server listening on 0.0.0.0:8080 with 4 workers ready\n" \
                         "2026-12-25T09:14:07Z WARN  slow request GET /reports/weekly took 4812 ms total\n" \
                         "2026-12-25T09:14:09Z ERROR upstream closed the connection before sending headers\n" \
                         "2026-12-25T09:14:09Z INFO  retrying the request against the second upstream now"),
    S.kept("a-keep-prompt", "$ git log --oneline --graph --decorate --all --since='two weeks ago' | head -20\n" \
                            "$ git diff --stat origin/main...HEAD -- lib test docs ':!vendor' | tail -5\n" \
                            "$ bundle exec rake test TESTOPTS='--verbose --seed=4242'"),
    S.kept("a-keep-yaml", "service:\n  name: billing-worker\n  replicas: 3\n  resources:\n    memory: 512Mi\n" \
                          "    cpu: 250m\n  description: processes invoices that are waiting in the queue"),
    S.kept("a-keep-keyvalue", "Product: Weekly report builder for the finance and operations teams\n" \
                              "Version: 4.2.1 released on the twentieth of December this year\n" \
                              "Owner: platform team, with the on-call rotation as the backup"),
    S.kept("a-keep-diff", "diff --git a/lib/cache.rb b/lib/cache.rb\n@@ -10,7 +10,7 @@ class Cache\n" \
                          "   def fetch(key)\n-    @store[key] ||= yield\n+    @store.fetch(key) " \
                          "{ @store[key] = yield }\n   end"),
    S.kept("a-keep-json", "{\n  \"name\": \"report-builder\",\n  \"description\": \"Builds the weekly " \
                          "report for finance and operations\",\n  \"private\": true\n}"),
    S.kept("a-keep-table", "| setting | default | what it does                                      |\n" \
                           "|---------|---------|---------------------------------------------------|\n" \
                           "| retries | 3       | how often a request is sent again after a failure |"),
    S.kept("a-keep-numbered", "1. Stop the worker before you change the schedule of the nightly job.\n" \
                              "2. Change the schedule in the settings file of the production cluster.\n" \
                              "3. Start the worker again and watch the first run in the dashboard."),
    S.kept("a-keep-code", "def total(lines)\n  lines.sum { |line| line.quantity * line.unit_price }\n" \
                          "end\n\ndef tax(lines, rate:)\n  (total(lines) * rate).round(2)\nend"),
    S.kept("a-keep-continued", "curl --request POST https://api.example.com/v1/reports/weekly \\\n" \
                               "  --header 'Content-Type: application/json' \\\n" \
                               "  --data '{\"week\": 52, \"format\": \"pdf\"}'"),
    S.kept("a-keep-signature", "Please let me know whether the date still works for you.\n\nBest regards,\n" \
                               "Jordan Park\nPlatform Operations"),
    S.kept("a-keep-short-ko", "회의 안건\n배포 일정 확정\n장애 회고\n다음 분기 계획"),
    S.kept("a-keep-sentences", "The build is green again.\nI reverted the dependency update.\n" \
                               "We can try it once more after the holidays, when somebody has time to read " \
                               "the changelog."),
    S.kept("a-keep-shell-script", "set -euo pipefail\ncd \"$(dirname \"$0\")/..\"\n" \
                                  "rm -rf build/output build/cache build/reports build/coverage\n" \
                                  "mkdir -p build/output\nbundle exec rake assets:precompile RAILS_ENV=production")
  ].freeze

  B = [
    S.joined("b-en-screen-66", [:screen, 66,
      "Our retention policy keeps raw events for ninety days and daily aggregates for two years, so a " \
      "question about individual clicks from last spring can no longer be answered from the warehouse."]),
    S.joined("b-en-terminal-132", [:terminal, 132,
      "After upgrading the driver we saw that prepared statements were cached per connection rather than " \
      "per pool, which multiplied the memory used by the database server by the number of connections " \
      "and eventually made it refuse new ones during the evening peak."]),
    S.joined("b-en-words-60", [:words, 60,
      "A feature flag that nobody remembers is worse than no flag at all, because every reader has to " \
      "work out whether both branches are still alive."]),
    S.joined("b-en-padded-80", [:padded, 80,
      "The assistant finished the refactoring and all tests pass. It moved the retry logic into its own " \
      "class and removed the two copies that had drifted apart over the past year."]),
    S.joined("b-en-margin-110", [:margin, 110,
      "Nothing in the access log points at abuse. The spike is our own monitoring, which was configured " \
      "last week to fetch the status page from twelve regions every ten seconds, and the page is not cached."]),
    S.joined("b-ko-screen-100", [:screen, 100,
      "고객 문의 중 절반 이상이 비밀번호 재설정 메일이 오지 않는다는 내용이었는데, 확인해 보니 메일 발송 서비스의 " \
      "하루 한도를 넘긴 날마다 같은 문의가 몰렸습니다. 한도를 늘리고 남은 양을 알려 주는 경보를 추가했습니다."]),
    S.joined("b-ko-selected-72", [:selected, 72,
      "테스트가 가끔 실패하던 이유는 시간대에 따라 날짜가 달라지는 계산이 있었기 때문입니다. 기준 시각을 " \
      "고정해서 넘기도록 바꾸었더니 백 번을 반복해도 모두 통과했습니다."]),
    S.joined("b-ko-syllables-96", [:syllables, 96,
      "사용자가 파일을 올리는 동안 화면을 벗어나면 업로드가 조용히 취소되었는데 이제는 백그라운드에서 계속 " \
      "진행하고 끝나면 알림을 보여 주도록 바꾸었으며 실패한 경우에는 다시 시도할 수 있는 단추를 함께 보여 줍니다."]),
    S.joined("b-ko-terminal-88", [:terminal, 88,
      "보고서를 만드는 작업이 새벽 세 시에 겹쳐 실행되면서 같은 임시 파일을 서로 덮어쓰고 있었습니다. 작업마다 " \
      "별도의 임시 폴더를 쓰도록 바꾸었고 이전 실행이 끝나지 않았으면 다음 실행을 건너뛰게 했습니다."]),
    S.joined("b-mixed-screen-82", [:screen, 82,
      "Ruby 4.0에서는 frozen string literal이 기본값에 가까워졌기 때문에 문자열을 직접 수정하는 코드는 " \
      "dup을 먼저 호출해야 하고, 그렇지 않으면 FrozenError가 발생할 수 있습니다."]),
    S.joined("b-path-terminal-70", [:terminal, 70,
      "The log is at /var/lib/reports/output/2026/12/25/weekly-finance-operations-summary-final.log " \
      "if you want to read it yourself."]),
    S.joined("b-three-paragraphs-94",
             [:screen, 94,
              "We decided not to add a second database. The queries that are slow today are slow because " \
              "they scan the whole event table, and an index on the account column removes that scan."],
             [:screen, 94,
              "A second database would also mean a second backup, a second upgrade and a second set of " \
              "credentials, none of which the team has time to look after this quarter."],
             [:screen, 94,
              "We will look at the numbers again in March, when the holiday traffic is no longer part of " \
              "the average and the new index has been in place for two months."]),
    S.joined("b-heading-and-prose-74",
             "## Rollback plan",
             [:screen, 74,
              "Turn the flag off first and wait for the queue to drain; only after that deploy the previous " \
              "version, because the old code cannot read the new messages."]),
    S.joined("b-bulleted-wrapped-84",
             [:screen, 84,
              "Two problems are left, and both of them are older than this change, so I would not hold the " \
              "release for either of them."],
             "- the export button stays disabled\n- the date picker ignores the locale"),
    S.joined("b-one-break-ko", [:screen, 100,
      "어제 말씀하신 화면 캡처를 확인했는데, 글꼴이 깨지는 문제는 저희 쪽 설정이 아니라 사용하신 브라우저의 " \
      "확장 기능 때문으로 보입니다."]),
    S.joined("b-cmd-terminal-120", [:terminal, 120,
      "kubectl --context production --namespace billing get pods --selector app=invoice-worker,tier=batch " \
      "--field-selector status.phase!=Running --output custom-columns=NAME:.metadata.name,AGE:.metadata.age"]),

    S.kept("b-keep-poem-long", "I walked along the harbour when the tide was going out,\n" \
                               "and the gulls were arguing over what the boats had left behind,\n" \
                               "an old man mended netting and he did not look about,\n" \
                               "for he had seen a thousand evenings of that very kind."),
    S.kept("b-keep-poem-ko", "겨울 아침 창가에 앉아\n식은 차를 다시 데운다\n말하지 못한 것들이\n컵 바닥에 가라앉아 있다"),
    S.kept("b-keep-log-bracket", "[09:14:02] starting the nightly export for 1284 accounts in three batches\n" \
                                 "[09:16:40] batch one of three finished without any rejected rows at all\n" \
                                 "[09:19:11] batch two of three finished with four rejected rows to inspect\n" \
                                 "[09:21:55] batch three of three finished, writing the summary file now"),
    S.kept("b-keep-ls", "-rw-r--r--. 1 app app  48211 Dec 25 09:14 weekly-finance-summary-2026-w52.pdf\n" \
                        "-rw-r--r--. 1 app app  51877 Dec 18 09:13 weekly-finance-summary-2026-w51.pdf\n" \
                        "-rw-r--r--. 1 app app  47002 Dec 11 09:15 weekly-finance-summary-2026-w50.pdf"),
    S.kept("b-keep-stack", "lib/report/builder.rb:41:in 'fetch': key not found: :currency (KeyError)\n" \
                           "\tfrom lib/report/builder.rb:28:in 'block in build_rows_for_account'\n" \
                           "\tfrom lib/report/builder.rb:26:in 'each_with_object'\n" \
                           "\tfrom bin/report:12:in '<main>'"),
    S.kept("b-keep-markdown", "# Release notes\n\n## Added\n- export to PDF\n- a setting for the week start\n\n" \
                              "## Fixed\n- the date picker follows the locale"),
    S.kept("b-keep-quote", "> We should not ship on the last working day of the year, whatever the pressure\n" \
                           "> from sales, because nobody will be there to notice when something goes wrong."),
    S.kept("b-keep-sql", "SELECT account_id, date_trunc('week', created_at) AS week, sum(amount) AS total\n" \
                         "FROM invoices\nWHERE created_at >= now() - interval '8 weeks'\n" \
                         "GROUP BY account_id, week\nORDER BY week DESC, total DESC"),
    S.kept("b-keep-env", "DATABASE_URL=postgres://reports:secret@db.internal.example.com:5432/reports\n" \
                         "REDIS_URL=redis://cache.internal.example.com:6379/2\nLOG_LEVEL=info"),
    S.kept("b-keep-addresses", "https://docs.example.com/platform/reference/configuration\n" \
                               "https://docs.example.com/platform/reference/environment-variables\n" \
                               "https://docs.example.com/platform/guides/rotating-credentials-safely"),
    S.kept("b-keep-recipe", "Ingredients for four\n2 cups of short grain rice\n3 cups of water\n" \
                            "a pinch of salt\nsesame oil to finish"),
    S.kept("b-keep-chat", "민수: 배포 끝났나요? 고객사에서 지금 확인하겠다고 연락이 왔습니다.\n" \
                          "지영: 네, 방금 끝났고 상태 화면도 모두 정상으로 돌아왔습니다.\n" \
                          "민수: 좋습니다. 바로 전달하겠습니다."),
    S.kept("b-keep-toc", "Introduction and goals of the migration ........................ 1\n" \
                         "Current architecture and its known limits ...................... 4\n" \
                         "Proposed design, step by step .................................. 9"),
    S.kept("b-keep-box", "┌──────────┬───────────────────────────────┐\n" \
                         "│ service  │ state after the restart       │\n" \
                         "│ billing  │ healthy, three replicas ready │\n└──────────┴───────────────────────────────┘"),
    S.kept("b-keep-todo", "[ ] write the announcement for the finance and operations teams\n" \
                          "[x] move the schedule of the nightly job to two in the morning\n" \
                          "[ ] delete the old reports that are older than two years"),
    S.kept("b-keep-headers", "From: Platform Operations <ops@example.com>\nTo: Finance <finance@example.com>\n" \
                             "Subject: the weekly report moves to Monday mornings from January")
  ].freeze
end
