## The invented project of the full-window layout stories
## (`agent_harbor/synthetic_layout_project.nim`, `noir-space-ship`) holds
## together: its ids are unique, every waiting session has exactly one inbox
## item and no other session has one, each platform's test counts add up and
## agree with what the stories say, every timeline ends with its own
## session's last words, the review record's Verification joins all six
## tests of the catalog, each shield milestone's verification counts are
## its plan entries' and add up to them, and the executor summary's parts
## add up to its whole.
##
## No test doubles: the data is read through nim-agents' own readers and
## reducers (`inboxFromJson`, `parseReviewRecord`, `applyTestRunEvent`,
## `joinVerifications`) and the viewmodels' own sources and viewmodels
## (`TimelineDataSource` with `SessionTimelineVM`, `ScriptedActionSource`
## with `ChangesVM`). Expected values (counts, kinds, last lines, the diff's
## files) are written out by hand, never computed from the module under test.
##
## Three invariants were shown to fail on a planted break: two sessions
## sharing an id, the macOS platform counting six passed, and a
## Verification entry's status changed in the plan (the pinned milestone
## counts). The breaks are planted by hand, not here.

import std/[json, sequtils, sets, strutils, unittest]
import isonim/core/[owner, signals]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/synthetic_layout_project
import nim_agents/agent_harbor/test_runs

const
  Dot = " \xC2\xB7 "

proc allProjectIds(): seq[string] =
  for id in ProjectSessionIds: result.add id
  for id in ProjectInitiativeIds: result.add id

proc duplicates(ids: openArray[string]): seq[string] =
  var seen = initHashSet[string]()
  for id in ids:
    if id in seen: result.add id
    seen.incl id

proc lastTopLine(vm: SessionTimelineVM): TimelineLine =
  for line in vm.lines:
    if line.indent == 0: result = line

proc timelineVM(sessionId: string): SessionTimelineVM =
  result = newSessionTimelineVM(layoutTimelineSource(), sessionId)
  result.load()

suite "ids":
  test "every session and initiative id is unique, and there are twelve and four":
    check ProjectSessionIds.len == 12
    check ProjectInitiativeIds.len == 4
    check duplicates(allProjectIds()).len == 0
    check toHashSet(allProjectIds()).len == 16

  test "every other id of the project is unique too":
    var items: seq[string]
    for moment in LayoutProjectMoments:
      var inMoment: seq[string]
      for item in layoutInbox(moment).items: inMoment.add item.id
      check duplicates(inMoment).len == 0
      for id in inMoment:
        if id notin items: items.add id
    # The item of a session is the same item at every moment it waits.
    check items.len == 4
    var tests: seq[string]
    for t in projectCatalogTests(): tests.add t.id
    check duplicates(tests).len == 0
    check tests.len == 6
    let others = items & tests & @[LayoutRunId, FailingRecording]
    check duplicates(others & allProjectIds()).len == 0
    for sessionId in [ClampSession, DrainedTestSession]:
      var executions: seq[string]
      for event in layoutTimeline(sessionId):
        if event{"type"}.getStr == "tool_use":
          executions.add event["tool_execution_id"].getStr
      check executions.len > 0
      check duplicates(executions).len == 0

suite "the inbox":
  test "every waiting session has exactly one item, and no other session has one":
    for moment in LayoutProjectMoments:
      let inbox = layoutInbox(moment)
      let waiting = waitingSessions(moment)
      var itemSessions: seq[string]
      for item in inbox.items: itemSessions.add item.session.id
      for sessionId in ProjectSessionIds:
        let count = itemSessions.countIt(it == sessionId)
        if sessionId in waiting:
          check count == 1
        else:
          check count == 0
      check itemSessions.len == waiting.len
      for sessionId in itemSessions: check sessionId in ProjectSessionIds

  test "the items, in the server's order, of the kind each session's wait implies":
    proc line(moment: string): seq[string] =
      for item in layoutInbox(moment).items:
        result.add $item.position & " " & $item.kind & " " & $item.effectivePriority &
          " " & item.session.title
    check line("default-layout") == @[
      "1 blocked_question high Fix the negative-field test that times out on macOS",
      "2 blocked_question normal Make calculate_damage safe for masses above u32",
      "3 ended_turn low Write the 0.4 changelog"]
    check line("task-details") == @[
      "1 blocked_question high Add a test for an asteroid field that drains the shield",
      "2 blocked_question high Fix the negative-field test that times out on macOS",
      "3 blocked_question normal Make calculate_damage safe for masses above u32",
      "4 ended_turn low Write the 0.4 changelog"]
    # The clamp session is at work and the drained-field session is done at
    # the default moment: neither waits.
    check ClampSession notin waitingSessions("default-layout")
    check DrainedTestSession notin waitingSessions("default-layout")
    check ClampSession notin waitingSessions("task-details")

  test "every item has its page, about its own session, saying its own words":
    for moment in LayoutProjectMoments:
      let inbox = layoutInbox(moment)
      let pages = layoutInboxDetails(moment)
      check pages.len == inbox.items.len
      for i, item in inbox.items:
        check pages[i].itemId == item.id
        check pages[i].sessionId == item.session.id
        check pages[i].kind == item.kind
        if item.kind == ikBlockedQuestion:
          check pages[i].prompt == item.question
          check pages[i].options.len == 2
        else:
          check pages[i].lastReply == ChangelogLastWords
    let pages = layoutInboxDetails("task-details")
    check pages[0].prompt == "Should drained_field_fails expect the shield at " &
      "exactly 0 after pass 5, or anything below 1?"
    check pages[1].prompt.startsWith("negative_field_fails takes 41 s on macos-arm64")
    check pages[2].prompt.startsWith("Cast the masses to u64")

  test "the inbox source serves the moment's inbox":
    let source = layoutInboxSource("default-layout")
    check source.inbox.items.len == 3
    check source.details.len == 3
    expect ValueError: discard layoutInbox("needs-input")

suite "the test runs":
  test "each platform's counts add up to the catalog and to its served totals":
    let run = layoutTestRun()
    check run.platformRuns.len == 3
    for p in LayoutPlatforms:
      let counts = run.countsOf(platformKey(p))
      check counts.passed + counts.failed + counts.skipped + counts.errored +
        counts.cancelled == 6
      var served: TestCounts
      for r in run.platformRuns:
        if platformKey(r.platform) == platformKey(p):
          check r.hasTotals
          served = r.totals
      check served == counts
    check countsText(run.countsOf(platformKey(LinuxX86))) == "6 passed"
    check countsText(run.countsOf(platformKey(LinuxArm))) == "6 passed"
    check countsText(run.countsOf(platformKey(MacArm))) == "5 passed" & Dot & "1 failed"
    check summaryLine(run) == "Ran 6 tests on 3 platforms: 5 passed, 1 failed"

  test "macOS took 33.8 s, and its failing test is recorded as the stories open it":
    let run = layoutTestRun()
    let mac = platformKey(MacArm)
    var total = 0'i64
    for t in projectCatalogTests():
      check run.hasCell(mac, t.id)
      total += run.cell(mac, t.id).durationMs
    check total == 33_770
    for p in LayoutPlatforms:
      for t in projectCatalogTests():
        let c = run.cell(platformKey(p), t.id)
        if c.status == tsFailed:
          check platformKey(p) == mac
          check t.name == "negative_field_fails"
          check c.failure == "timed out after 30 s"
          check c.recording == recRecorded
          check c.trace == "agent-harbor://trace/rec-negative-macos"
        else:
          check c.status == tsPassed
          check c.recording == recNone

  test "every platform discovers the same six tests, and every one can record":
    let source = layoutTestRunsSource()
    check source.sessionId == ClampSession
    check source.offers.len == 3
    check source.catalogs.len == 3
    for c in source.catalogs:
      check c.tests.mapIt(it.name) == @["shield_never_negative", "drained_field_fails",
        "regeneration_never_exceeds_capacity", "positive_field_survives",
        "negative_field_fails", "status_report_prints_percentage"]
      check c.tests.mapIt(it.line) == @[4, 15, 27, 38, 46, 55]
    for o in source.offers:
      check recordAbsence(o, "nargo") == ""

suite "the timelines":
  test "every timeline's last line is its own session's last words":
    createRoot proc(dispose: proc()) =
      let clamp = timelineVM(ClampSession)
      let drained = timelineVM(DrainedTestSession)
      check clamp.state.val == asReady
      check drained.state.val == asReady
      check clamp.lastTopLine.text == "Clamped the damage to remaining_shield at " &
        "src/shield.nr:34; re-running shield_never_negative."
      check clamp.lastTopLine.itemKind == "agent"
      check drained.lastTopLine.text == "Should drained_field_fails expect the shield " &
        "at exactly 0 after pass 5, or anything below 1?"
      check drained.lastTopLine.itemKind == "question"
      # No line of one timeline says the other session's last words.
      for line in clamp.lines:
        check DrainedQuestion notin line.text
      for line in drained.lines:
        check ClampLastWords notin line.text
      dispose()

  test "the question the drained-field timeline ends on is its inbox item's":
    let events = layoutTimeline(DrainedTestSession)
    check events[^1]["type"].getStr == "agent_question"
    check events[^1]["prompt"].getStr == DrainedQuestion
    check DrainedTestSession in waitingSessions("task-details")
    check layoutInbox("task-details").items[0].question == DrainedQuestion

  test "the clamp session is still at work: its last command has no result":
    let events = layoutTimeline(ClampSession)
    var started, finished: seq[string]
    for e in events:
      if e{"type"}.getStr == "tool_use": started.add e["tool_execution_id"].getStr
      if e{"type"}.getStr == "tool_result": finished.add e["tool_execution_id"].getStr
    check started.filterIt(it notin finished) == @["c5"]
    check events.filterIt(it{"type"}.getStr == "status").mapIt(it["status"].getStr) ==
      @["running"]

  test "each timeline ends when its session was last active":
    # The clamp session started 38 minutes ago and was last active a minute
    # ago; the drained-field session 61 and 2.
    check layoutTimeline(ClampSession)[^1]["timestamp"].getBiggestInt == 37'i64 * 60 * 1_000_000
    check layoutTimeline(DrainedTestSession)[^1]["timestamp"].getBiggestInt == 59'i64 * 60 * 1_000_000
    expect ValueError: discard layoutTimeline(OverflowSession)

suite "the review record":
  test "Verification joins all six tests of the catalog, each once":
    let record = shieldRecord()
    var entries: seq[VerificationEntry]
    for m in record.milestones:
      for v in m.verifications: entries.add v
    let joined = joinVerifications(projectCatalogTests(), entries)
    check joined.len == 6
    var ids: seq[string]
    for j in joined:
      check j.reason == ""
      check j.testId.len > 0
      ids.add j.testId
    check duplicates(ids).len == 0
    check toHashSet(ids) == toHashSet(projectCatalogTests().mapIt(it.id))

  test "the plan's milestones, Spec Changes, details and key files":
    let record = shieldRecord()
    check record.milestones.mapIt(it.id & " " & it.status) == @[
      "SH-M0 completed", "SH-M1 in_progress", "SH-M2 in_progress", "SH-M3 blocked",
      "SH-M4 completed"]
    let changes = specChangesOf(record.milestones)
    check changes.len == 4
    for c in changes: check c.problems.len == 0
    check changes.mapIt($it.approval.state) == @["approved", "editorial", "pending", "approved"]
    check record.milestones[1].implementationDetails.contains("calculate_damage")
    check record.milestones[1].keySourceFiles.mapIt(it.path) == @["src/shield.nr", "src/tests.nr"]

  test "every shield milestone's verification counts are the plan's":
    # Pinned by hand from the plan's Verification entries: SH-M0 two passing,
    # SH-M1 one passing and one pending, SH-M2 one pending, SH-M3 none, SH-M4
    # one passing.
    proc line(c: VerificationCounts): string =
      $c.passing & " passing, " & $c.failing & " failing, " & $c.pending & " pending"
    check shieldMilestoneCounts().mapIt(it.milestoneId & ": " & line(it.counts)) == @[
      "SH-M0: 2 passing, 0 failing, 0 pending",
      "SH-M1: 1 passing, 0 failing, 1 pending",
      "SH-M2: 0 passing, 0 failing, 1 pending",
      "SH-M3: 0 passing, 0 failing, 0 pending",
      "SH-M4: 1 passing, 0 failing, 0 pending"]
    check testsText(shieldMilestoneCounts()[3].counts) == "no tests"
    # And each is the count, by status, of the entries the Tests tab shows
    # for that milestone.
    let record = shieldRecord()
    let derived = shieldMilestoneCounts()
    check derived.mapIt(it.milestoneId) == record.milestones.mapIt(it.id)
    for i, m in record.milestones:
      check derived[i].counts.passing == m.verifications.countIt(it.status == vsPassing)
      check derived[i].counts.failing == m.verifications.countIt(it.status == vsFailing)
      check derived[i].counts.pending == m.verifications.countIt(it.status == vsPending)
      check m.verifications.allIt(it.status != vsUnknown)
    var grouped = 0
    for g in testGroups(record.milestones): grouped += g.entries.len
    check grouped == 6

  test "the counts add up to the plan's Verification entries":
    var entries = 0
    for m in shieldRecord().milestones: entries += m.verifications.len
    var total: VerificationCounts
    for m in shieldMilestoneCounts():
      total.passing += m.counts.passing
      total.failing += m.counts.failing
      total.pending += m.counts.pending
    check entries == 6
    check total.passing + total.failing + total.pending == entries
    check total == VerificationCounts(passing: 4, failing: 0, pending: 2)

  test "an edited plan's status moves its milestone's count":
    # The derivation reads the text it is given, not a stored copy.
    let edited = ShieldPlan.replace(
      "status: passing 2026-11-04 at 9b81d02", "status: failing 2026-11-05 at 4f2c9e1b")
    check edited != ShieldPlan
    let counts = shieldMilestoneCounts(edited)
    check counts[0].counts == VerificationCounts(passing: 1, failing: 1)
    check counts[1].counts == shieldMilestoneCounts()[1].counts
    let unknown = ShieldPlan.replace("status: pending\n\n*** Implementation Details",
                                     "status: flaky\n\n*** Implementation Details")
    check unknown != ShieldPlan
    check shieldMilestoneCounts(unknown)[1].counts ==
      VerificationCounts(passing: 1, pending: 1)

  test "the change: the clamp committed in one hunk, and one uncommitted file":
    check describe(clampChange()) == @[
      "M src/shield.nr +4 \xE2\x88\x921 committed",
      "M README.md +2 \xE2\x88\x920 uncommitted"]
    let committed = parseUnifiedDiff(ClampCommitted)
    check committed.files.len == 1
    check committed.files[0].hunks.len == 1

  test "the Changes panel opens on Spec Changes":
    createRoot proc(dispose: proc()) =
      let vm = newChangesVM(layoutChangesSource(), layoutChangesScope())
      vm.load()
      check vm.activeTab.val == rtSpecChanges
      var line: seq[string]
      for t in vm.tabs:
        line.add (if t.active: "*" else: "") & t.label & " " & $t.count
      # The four Spec Changes entries lead, with something in every tab.
      check line[0] == "*Spec Changes 4"
      for t in vm.tabs: check t.count > 0
      dispose()

suite "executors and token usage":
  test "the executor summary's parts add up, and cover every test platform":
    check LayoutExecutors.total == 5
    check LayoutExecutors.available == 3
    var total, available: int
    for c in LayoutExecutors.byOs:
      check c.available <= c.total
      total += c.total
      available += c.available
    check total == LayoutExecutors.total
    check available == LayoutExecutors.available
    let keys = LayoutExecutors.byOs.mapIt(it.os)
    for p in LayoutPlatforms: check osOfPlatform(p) in keys
    let served = executorSummaryJson()
    check served["total"].getInt == 5
    check served["available"].getInt == 3
    check served["byOs"]["macos"]["available"].getInt == 1

  test "token usage is the clamp session's, inside its context window":
    check ClampTokenUsage.sessionId == ClampSession
    check ClampTokenUsage.totalInputTokens + ClampTokenUsage.totalOutputTokens == 71_200
    check ClampTokenUsage.totalInputTokens + ClampTokenUsage.totalOutputTokens <
      ClampTokenUsage.maxTokens
