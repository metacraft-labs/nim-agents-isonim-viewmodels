## The Tests panel's viewmodel (`TestRunsVM`) and the feed it shares with
## other surfaces (`TestRunFeed`): per-platform rows and final statuses as a
## run's events stream, a disabled Record with its reason, an unservable
## platform refused by name, the headline's arms, cancel asking first, the
## open control's modes, the requests a press builds, the keyboard, and the
## folds of the generated fixture set's test runs.
##
## Test doubles, and why each is justified:
##
## - `ScriptedTestRunSource` (through `testRunsFixture`) is the prototypes'
##   production source for test runs: the test-run reads are only proposed
##   and the prototypes may not write to a server, so every story reads and
##   writes through it. Its record is what the write tests read, and its
##   `startScript` and `sendUpdate` are the run's event stream.
## - The package's stand-in source (`stand_in_sources.nim`), standing in
##   front of the scripted source, for what that source cannot stage:
##   - with no way to send an action (`noActions`, the seam's base answer):
##     a source that must never show a press as sent;
##   - holding the platforms and runs from its second load on (`heldReload`),
##     as a slow server would: the only way to observe the feed between a
##     `load` clearing its data and the first answer, which a synchronous
##     source never leaves room for;
##   - holding its platform, catalog, run and record reads while each is in
##     `holding` (`heldReads`), every held read answered when the test says
##     with the scripted source's own answer at that time: a server whose
##     reads answer late and out of order, so that an answer for a replaced
##     load, one delivered inside the batch of a reload, and one after the
##     panel was disposed can be delivered on demand. No other seam source
##     does that for test runs: the scripted and fixture sources answer
##     while called, `PendingDataSource` never answers, and the host-fed and
##     live sources serve no test runs. It can also fail the runs read alone
##     (`failing`), which the scripted source's one error (every test-run
##     read) cannot.
## - `PendingDataSource` and `FailingDataSource` are the seam's state sources.
##
## Expected values are written out by hand from the invented runs
## (`synthetic_test_runs.nim`), never computed through the reducer. The
## readiness marks run on `FakeAsyncContext`; nothing reads wall time.

import std/[json, monotimes, os, strutils, times, unittest]
import isonim/core/[batch, computation, owner, signals]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents/agent_harbor/[test_runs, trace_links]
import nim_agents_isonim_viewmodels

const Dot = " \xC2\xB7 "

proc inner(source: StandInDataSource): ScriptedTestRunSource =
  ## The scripted source the stand-in stands in front of.
  ScriptedTestRunSource(source.over)

proc noActions(inner: ScriptedTestRunSource): StandInDataSource =
  ## `inner`'s reads, and no way to send an action.
  newStandInDataSource(standInSourceParams(label = "reads only", over = inner,
                                           noActions = true))

proc heldReload(inner: ScriptedTestRunSource): StandInDataSource =
  ## `inner`'s reads, with no way to send an action; `holdLater` holds its
  ## platforms and runs from then on, never answered.
  newStandInDataSource(standInSourceParams(label = "held reload", over = inner,
                                           noActions = true))

proc holdLater(source: StandInDataSource) =
  source.holding = {slTestPlatforms, slSessionTestRuns}

proc heldReads(fixture: string; sending = false): StandInDataSource =
  ## The scripted source's reads, each held while its load is in `holding`
  ## (nothing at first); it sends the operator's actions through the
  ## scripted source (its script answers them, or holds them pending) only
  ## when `sending`.
  newStandInDataSource(standInSourceParams(label = "held reads",
    over = ScriptedTestRunSource(testRunsFixture(fixture)), noActions = not sending))

proc release[T](held: HeldCalls[T]) =
  ## Every read held so far, in order, each answered with the scripted
  ## source's answer now (one answered before is delivered again).
  for at in 0 .. held.high: held.release(at)

proc failRuns(source: StandInDataSource; reason: string) =
  ## A runs read fails with `reason` (`""`: answers again), read when the
  ## read answers; the platforms and catalogs still answer.
  if reason.len > 0:
    source.failure = reason
    source.failing.incl slSessionTestRuns
  else: source.failing.excl slSessionTestRuns

let LinuxKey = platformKey(LinuxX86)
let LinuxArmKey = platformKey(LinuxArm)
let MacKey = platformKey(MacArm)
let WindowsKey = platformKey(WindowsX86)
let WindowsArmKey = platformKey(WindowsArm)

proc testsOver(fixture: string): TestRunsVM =
  result = newTestRunsVM(testRunsFixture(fixture), testRunsScope())
  result.load()

proc scripted(vm: TestRunsVM): ScriptedTestRunSource =
  ScriptedTestRunSource(vm.feed.source)

proc cellWords(vm: TestRunsVM; testId: string): seq[string] =
  ## `<platform label> <status word>` for each platform switched on.
  for g in vm.groups:
    for r in g.rows:
      if r.testId == testId:
        for c in r.cells: result.add c.label & " " & c.statusWord

proc rowOf(vm: TestRunsVM; testId: string): TestRowView =
  for g in vm.groups:
    for r in g.rows:
      if r.testId == testId: return r

proc cellOf(vm: TestRunsVM; testId, platform: string): TestCellView =
  for c in vm.rowOf(testId).cells:
    if c.platform == platform: return c

let depth = relayTestId("test_depth_metric_reports_each_queue")
let bound = relayTestId("test_queue_bound_holds")
let window = relayTestId("relay_codec::window::tests::slides")
let roundTrip = relayTestId("relay_codec::frame::tests::round_trip")

suite "the feed: platforms, catalogs and the Verification join":
  test "the catalog's order, by file, never sorted; one cell per platform switched on":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("populated")
      check vm.state == asReady
      check vm.platformKeys == @[LinuxKey, LinuxArmKey, MacKey, WindowsKey]
      var files: seq[string]
      for g in vm.groups: files.add g.file & " " & $g.count
      check files == @["tests/test_queue.py 4", "tests/test_metrics.py 2",
                       "tests/test_flow.py 3", "crates/relay-codec/src/frame.rs 2",
                       "crates/relay-codec/src/window.rs 1"]
      check vm.groups[0].rows[0].name == "test_queue_bound_holds"
      check vm.groups[0].rows[3].name == "test_queue_drains_in_order"
      check vm.cellWords(bound) == @["Linux x86-64 not run", "Linux arm64 not run",
                                     "macOS arm64 not run", "Windows x86-64 not run"]
      # The Windows catalog lacks the window test: not discovered there.
      check vm.runAbsence(window, WindowsKey) == NotDiscoveredText
      check vm.runAbsence(window, LinuxKey) == ""
      vm.setPlatform(MacKey, false)
      check vm.cellWords(bound).len == 3
      check vm.headline == "12 tests, not run yet"
      vm.dispose()
      disposeRoot()

  test "the plan's Verification entries tag their tests; one the catalog lacks is listed with why":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("not-in-catalog")
      check vm.rowOf(bound).milestones == @["RB-M1"]
      check vm.rowOf(depth).milestones == @["RB-M2"]
      check vm.rowOf(roundTrip).milestones.len == 0
      let missing = vm.notInCatalog
      check missing.len == 1
      check missing[0].entry.testName == "test_runbook_links_resolve"
      check missing[0].entry.milestoneId == "RB-M3"
      check missing[0].reason == "No test in the catalog is named test_runbook_links_resolve"
      vm.dispose()
      disposeRoot()

  test "loading, error, empty, no platform, discovering and a failed discovery":
    createRoot proc(disposeRoot: proc()) =
      let loading = testsOver("loading")
      check loading.state == asLoading
      check loading.notice == TestsLoadingNotice
      check loading.headline == ""
      let error = testsOver("error")
      check error.state == asError
      check error.error == TestRunsErrorText
      check error.notice == ""
      let empty = testsOver("empty")
      check empty.notice == TestsEmptyNotice
      check empty.hint == TestsEmptyHint
      check empty.headline == "no tests found"
      let none = testsOver("no-platform")
      check none.notice == NoPlatformNotice
      check none.hint == NoPlatformHint
      check none.runAllAbsence == NoPlatformNotice
      check none.recordAllAbsence == NoPlatformNotice
      check not none.run()
      let discovering = testsOver("discovering")
      check discovering.platformHeads[2].catalogWord == "Discovering tests on macOS arm64\xE2\x80\xA6"
      check discovering.runAbsence(bound, MacKey) == NotDiscoveredText
      check discovering.cellWords(bound).len == 4   # the others still listed
      let failed = testsOver("discovery-failed")
      check failed.platformHeads[3].catalogWord ==
        "Discovery failed on Windows x86-64: pytest could not import tests/conftest.py"
      check failed.testCount == 12
      for vm in [loading, error, empty, none, discovering, failed]: vm.dispose()
      disposeRoot()

  test "the folds of the generated fixture set's test runs":
    # Every run the fixture source serves, as its event stream, through the
    # same reducer the feed folds with: one cell per platform and test, and
    # the counts the run's own totals give.
    let source = newFixtureDataSource()
    var captures: seq[TestRunCapture]
    source.loadTestRuns(proc(answer: DataResult[seq[TestRunCapture]]) =
      doAssert answer.ok, answer.error
      captures = answer.value)
    check captures.len >= 2
    for capture in captures:
      checkpoint capture.name
      let events = parseJson(capture.testRunEventsJson)
      check events.kind == JArray and events.len > 0
      var state = TestRunState(id: events[0]{"testRunId"}.getStr)
      var totals: TestCounts
      var hasTotals = false
      var finishedIds: seq[(string, string)]
      for node in events:
        let e = testRunEventFromJson(node)
        discard state.applyTestRunEvent(e)
        if e.kind == tekRunFinished and e.hasTotals:
          totals = e.totals
          hasTotals = true
        if e.kind == tekTestFinished and (platformKey(e.platform), e.testId) notin finishedIds:
          finishedIds.add (platformKey(e.platform), e.testId)
      var cells = 0
      for run in state.platformRuns:
        for testId in state.order:
          if state.hasCell(platformKey(run.platform), testId): inc cells
      check cells >= finishedIds.len
      let counts = state.countsOf
      check counts.passed + counts.failed + counts.skipped + counts.errored >= finishedIds.len
      if hasTotals and AgentHarborFixtureSet == "synthetic":
        check counts.passed == totals.passed
        check counts.failed == totals.failed
        check counts.skipped == totals.skipped
    if AgentHarborFixtureSet == "synthetic":
      var names: seq[string]
      for c in captures: names.add c.name
      check names == @["units-library-tests", "scheduler-tests"]
      var units = TestRunState(id: "synthetic-units-library-tests")
      for node in parseJson(captures[0].testRunEventsJson):
        discard units.applyTestRunEvent(testRunEventFromJson(node))
      let key = platformKey(["os.linux", "arch.x86_64"])
      check units.order.len == 5
      check units.order[0].endsWith("test_metres_to_feet")
      check units.cell(key, units.order[0]).recording == recRecorded
      check units.cell(key, units.order[2]).status == tsFailed
      check units.cell(key, units.order[4]).status == tsSkipped
      check countsText(units.countsOf) == "3 passed" & Dot & "1 failed" & Dot & "1 skipped"
      var scheduler = TestRunState(id: "synthetic-scheduler-tests")
      for node in parseJson(captures[1].testRunEventsJson):
        discard scheduler.applyTestRunEvent(testRunEventFromJson(node))
      check scheduler.platformRuns.len == 1
      check platformKey(scheduler.platformRuns[0].platform) == MacKey
      check scheduler.countsOf.passed == 3
      check scheduler.cell(key, scheduler.order[0]).status == tsNotRun   # another platform's

suite "per-platform rows and final statuses":
  test "test_test_runs_vm_per_platform_rows_stream_to_their_final_statuses":
    # One test run on two platforms: the two cells move queued, running and
    # end in their own statuses as the events stream, each with its backend.
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("populated")
      let source = vm.scripted
      source.startScript = @[
        runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
        testStartedEvent("", LinuxX86, depth),
        runStartedEvent("", WindowsX86, "reprobuild", "pytest"),
        testFinishedEvent("", LinuxX86, depth, "passed", 30),
        testStartedEvent("", WindowsX86, depth),
        failureEvent("", WindowsX86, depth, "uplink gauge missing", "tests/test_metrics.py", 21),
        testFinishedEvent("", WindowsX86, depth, "failed", 41),
        runFinishedEvent("", LinuxX86),
        runFinishedEvent("", WindowsX86)]
      vm.setPlatform(LinuxArmKey, false)
      vm.setPlatform(MacKey, false)
      check vm.run(RunScope(kind: scTest, testId: depth))
      check source.record == @["start-test-run session=" & TestRunsSessionId &
        " choices=" & depth & " platform=" & LinuxKey & " platform=" & WindowsKey &
        " record=none reuse=certified"]
      check vm.cellWords(depth) == @["Linux x86-64 queued", "Windows x86-64 queued"]
      check vm.headline == RunningHeadline
      var seen: seq[seq[string]]
      while source.playNext():
        let words = vm.cellWords(depth)
        if seen.len == 0 or seen[^1] != words: seen.add words
      check seen == @[
        @["Linux x86-64 queued", "Windows x86-64 queued"],   # run-started: still queued
        @["Linux x86-64 running", "Windows x86-64 queued"],
        @["Linux x86-64 passed", "Windows x86-64 queued"],
        @["Linux x86-64 passed", "Windows x86-64 running"],
        @["Linux x86-64 passed", "Windows x86-64 failed"]]
      check vm.cellOf(depth, LinuxKey).cell.backend == "reprobuild"
      check vm.cellOf(depth, WindowsKey).cell.failure == "uplink gauge missing"
      check vm.cellOf(depth, WindowsKey).durationText == "41 ms"
      check vm.headline == "1 passed" & Dot & "1 failed"
      var heads: seq[string]
      for h in vm.platformHeads:
        if h.enabled: heads.add h.label & ": " & h.runWord
      check heads == @["Linux x86-64: 1 passed", "Windows x86-64: 1 failed"]
      vm.dispose()
      disposeRoot()

  test "every status, the run's diagnostics, and the headline's counts":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("finished")
      vm.setPlatform(LinuxArmKey, false)   # not in the run: not run there
      check vm.headline == "31 passed" & Dot & "2 failed" & Dot & "1 errored" & Dot & "1 skipped"
      check vm.cellWords(depth) == @["Linux x86-64 failed", "macOS arm64 passed",
                                     "Windows x86-64 failed"]
      check vm.cellWords(window) == @["Linux x86-64 errored", "macOS arm64 passed",
                                      "Windows x86-64 not run"]
      check vm.rowOf(depth).statusWord == "failed"
      check vm.rowOf(window).statusWord == "errored"
      let failed = vm.cellOf(depth, LinuxKey).cell
      check failed.location.file == "tests/test_metrics.py" and failed.location.line == 21
      check failed.output.len == 2 and failed.output[1].stream == "stderr"
      let heads = vm.platformHeads
      check heads[3].diagnostics.len == 1
      check heads[3].diagnostics[0].level == "warning"
      check vm.cellOf(window, LinuxKey).cell.diagnostics[0].level == "error"
      check heads[0].runWord == "9 passed" & Dot & "1 failed" & Dot & "1 errored" & Dot & "1 skipped"
      check heads[0].backend == "reprobuild" and heads[2].backend == "ah-executors"
      vm.dispose()
      disposeRoot()

  test "one test, two platforms, two results":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("split")
      let shed = relayTestId("test_oldest_frame_is_shed")
      check vm.cellWords(shed) == @["Linux x86-64 passed", "Linux arm64 not run",
                                    "macOS arm64 not run", "Windows x86-64 failed"]
      check vm.cellOf(shed, LinuxKey).cell.backend == "ah-executors"
      check vm.cellOf(shed, WindowsKey).cell.backend == "reprobuild"
      vm.dispose()
      disposeRoot()

  test "a reused result is passed, with its certificate and no duration":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("reused")
      check vm.headline == "12 passed (3 reused)"
      let c = vm.cellOf(bound, LinuxKey)
      check c.cell.reused
      check c.durationText == ""
      check c.reusedTitle == "Reused: a test certificate (cert:relay/1@e4f5a6b) shows it " &
        "passed at this tree, so it was not run"
      check vm.cellOf(roundTrip, LinuxKey).durationText.len > 0
      vm.dispose()
      disposeRoot()

  test "a run with no test reported says no tests ran":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("populated"))
      var run = newTestRunState("run-9", @[LinuxX86], @["reprobuild"])
      run.foldEvents([runStartedEvent("run-9", LinuxX86, "reprobuild", "pytest"),
                      diagnosticEvent("run-9", LinuxX86, "error", "the executor lost its workspace"),
                      runFinishedEvent("run-9", LinuxX86, cancelled = true)])
      source.runs = @[run]
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.headline == NoTestsRanHeadline
      check vm.platformHeads[0].runWord == "cancelled"
      vm.dispose()
      disposeRoot()

suite "a disabled Record, and an unservable platform":
  test "test_test_runs_vm_record_disabled_with_the_reason":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("record-disabled")
      check not vm.canRecord(bound, WindowsKey)
      check vm.recordAbsence(bound, WindowsKey) == WindowsRecordReason
      check vm.cellOf(bound, WindowsKey).recordAbsence == WindowsRecordReason
      check vm.canRecord(bound, MacKey)                 # pytest records on macOS
      check vm.recordAbsence(roundTrip, MacKey) == MacCargoReason   # cargo does not
      check vm.canRecord(roundTrip, LinuxKey)
      check vm.canRun(bound, WindowsKey)                # Run stays available
      check vm.platformHeads[3].recordReason == WindowsRecordReason
      check vm.platformHeads[0].recordReason == ""
      check vm.recordSkipped == @[("Windows x86-64", WindowsRecordReason)]
      # The cell's Record sends nothing; the header's skips Windows.
      check not vm.record(RunScope(kind: scCell, testId: bound, platform: WindowsKey))
      check vm.scripted.record.len == 0
      check vm.record()
      check vm.scripted.record.len == 1
      check ("platform=" & WindowsKey) notin vm.scripted.record[0]
      check "record=failing" in vm.scripted.record[0]
      check "reuse=never" in vm.scripted.record[0]
      # The open control with no recorder: record-and-open, disabled.
      let mode = vm.openMode(bound, WindowsKey)
      check mode.kind == omRecordAndOpen
      check mode.absence == WindowsRecordReason
      check not vm.open(bound, WindowsKey)
      vm.dispose()
      disposeRoot()

  test "an unservable platform is refused by name; the others run":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("unservable")
      check vm.platformKeys[^1] == WindowsArmKey
      check vm.runAbsence(bound, WindowsArmKey) ==
        "No backend serves arch.aarch64 os.windows"
      for key in [LinuxArmKey, MacKey, WindowsKey]: vm.setPlatform(key, false)
      check vm.run(RunScope(kind: scTest, testId: bound))
      check vm.refusal.val == "Not started on Windows arm64: No backend serves arch.aarch64 os.windows"
      check vm.feed.runs.len == 1
      check vm.cellWords(bound) == @["Linux x86-64 queued", "Windows arm64 not run"]
      # Only the unservable platform: refused as a whole.
      vm.setPlatform(LinuxKey, false)
      check vm.run(RunScope(kind: scTest, testId: bound))
      check vm.refusal.val == "Not started: No backend serves arch.aarch64 os.windows"
      check vm.feed.runs.len == 1
      vm.dispose()
      disposeRoot()

  test "a start refused before it starts says why and queues nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("refused-unpushed")
      check vm.run()
      check vm.refusal.val == NotStartedPrefix & UnpushedReason
      check vm.feed.runs.len == 1
      check not vm.feed.latestRun.isActive
      vm.dispose()
      disposeRoot()

suite "a run in progress, and cancelling it":
  test "a platform with an active run offers no Run, and the others' cells stay pressable":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("running")
      check vm.headline == RunningHeadline
      check vm.runAbsence(bound, LinuxKey) == RunInProgressOnPlatformText
      check vm.runAbsence(bound, MacKey) == RunInProgressOnPlatformText   # queued is active
      check vm.runAbsence(bound, LinuxArmKey) == ""
      let heads = vm.platformHeads
      check heads[0].runWord == "running on reprobuild (pytest)"
      check heads[2].runWord == "queued on ah-executors"
      check vm.cellWords(relayTests()[4].id)[0] == "Linux x86-64 running"
      check vm.cellWords(relayTests()[5].id)[0] == "Linux x86-64 queued"
      vm.dispose()
      disposeRoot()

  test "test_test_runs_vm_cancel_asks_first_and_keeps_finished_cells":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("cancel")
      check vm.canCancel
      vm.cancel()
      check vm.confirming.val
      check vm.cancelQuestion == "Cancel the run on 3 platforms?"
      check vm.scripted.record.len == 0
      vm.keepRunning()
      check not vm.confirming.val
      check not vm.confirmCancel()
      check vm.scripted.record.len == 0
      vm.cancel()
      check vm.confirmCancel()
      check vm.scripted.record == @["cancel-test-run session=" & TestRunsSessionId &
                                    " test-run=run-2"]
      let tests = relayTests()
      check vm.cellWords(tests[0].id)[0] == "Linux x86-64 passed"
      check vm.cellWords(tests[2].id)[0] == "Linux x86-64 failed"
      check vm.cellWords(tests[4].id)[0] == "Linux x86-64 cancelled"
      check vm.cellWords(tests[4].id)[2] == "macOS arm64 cancelled"
      check not vm.canCancel
      check vm.headline == "3 passed" & Dot & "1 failed" & Dot & "32 cancelled"
      vm.dispose()
      disposeRoot()

  test "with nothing active, Cancel is disabled and sends nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("finished")
      check not vm.canCancel
      check vm.cancelAbsence == "No run is in progress"
      vm.cancel()
      check not vm.confirming.val
      check not vm.confirmCancel()
      check vm.scripted.record.len == 0
      vm.dispose()
      disposeRoot()

  test "a lost stream says so, and a resumed one stops saying it":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("stream-lost")
      let source = vm.scripted
      check vm.streamNotice == ""
      discard source.sendUpdate(TestRunUpdate(kind: truLost, testRunId: "run-2",
                                              reason: "the connection reset"))
      check vm.streamNotice == StreamLostPrefix
      check vm.feed.lostReason == "the connection reset"
      check vm.cellWords(relayTests()[0].id)[0] == "Linux x86-64 passed"   # rows as last known
      discard source.sendUpdate(TestRunUpdate(kind: truResumed, testRunId: "run-2"))
      check vm.streamNotice == ""
      discard source.sendEvent(testFinishedEvent("run-2", LinuxX86, relayTests()[4].id, "passed", 9))
      check vm.cellWords(relayTests()[4].id)[0] == "Linux x86-64 passed"
      vm.dispose()
      disposeRoot()

suite "the open control and the requests a press builds":
  test "test_test_runs_vm_open_existing_runs_nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let mode = vm.openMode(depth, LinuxKey)
      check mode.kind == omOpenExisting and mode.absence == ""
      check vm.open(depth, LinuxKey)
      check vm.scripted.record.len == 0
      check vm.traceRequests.val == 1
      let request = vm.requestedTrace.val
      check request.reference.kind == trkAgentHarbor
      check request.reference.id == OneTraceId
      check request.testId == depth and request.platform == LinuxKey
      check request.destination == tdNewTab
      check vm.openTitle(depth, LinuxKey) ==
        "Open the recorded trace. Opens in a new tab; Ctrl+click opens it in this tab."
      # Redirected (Ctrl): this tab.
      check vm.open(depth, LinuxKey, redirected = true)
      check vm.requestedTrace.val.destination == tdCurrentTab
      vm.dispose()
      disposeRoot()

  test "a recording that was not kept says so and offers no open of a trace":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let c = vm.cellOf(bound, LinuxKey)
      check c.cell.status == tsPassed
      check c.recordingWord == RecordingDiscardedText
      check c.open.kind == omRecordAndOpen
      vm.dispose()
      disposeRoot()

  test "Shift records again and opens the new trace once it is created":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      source.startScript = @[
        runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
        testStartedEvent("", LinuxX86, depth),
        testFinishedEvent("", LinuxX86, depth, "failed", 20),
        traceStartedEvent("", LinuxX86, depth, "ct-pytest"),
        traceCreatedEvent("", LinuxX86, depth, SecondTraceId),
        runFinishedEvent("", LinuxX86)]
      vm.shiftHeld.val = true
      check vm.openMode(depth, LinuxKey).kind == omRefreshAndOpen
      check vm.openTitle(depth, LinuxKey).startsWith("Record again, then open the new trace. ")
      check vm.open(depth, LinuxKey)
      check source.record.len == 1
      check "choices=" & depth in source.record[0]
      check "platform=" & LinuxKey in source.record[0]
      check "record=all" in source.record[0] and "reuse=never" in source.record[0]
      check vm.traceRequests.val == 0
      check vm.waitingToOpen == 1
      check source.playNext() and source.playNext() and source.playNext() and source.playNext()
      check vm.traceRequests.val == 0
      check source.playNext()   # trace-created
      check vm.traceRequests.val == 1
      check vm.requestedTrace.val.reference.id == SecondTraceId
      check vm.waitingToOpen == 0
      source.playAll()
      check vm.traceRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "a recorded cell can be opened while another platform runs, and a running cell cannot record":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recording")
      let rec = vm.openMode(depth, LinuxKey)
      check rec.kind == omRecordAndOpen
      check rec.absence == RunInProgressOnPlatformText
      check vm.cellOf(depth, LinuxKey).recordingWord == RecordingWord
      check vm.openMode(depth, MacKey).kind == omRecordAndOpen
      check vm.openMode(depth, MacKey).absence == ""
      vm.dispose()
      disposeRoot()

  test "Run, Record and the header's Record build their requests":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("populated")
      let source = vm.scripted
      source.script.setRule(oaStartTestRun, neverAnswered())
      check vm.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check source.record[^1] == "start-test-run session=" & TestRunsSessionId &
        " choices=" & bound & " platform=" & LinuxKey & " record=none reuse=certified"
      vm.setReuse(false)
      check vm.run(RunScope(kind: scCell, testId: bound, platform: MacKey))
      check "record=none" in source.record[^1] and "reuse=never" in source.record[^1]
      check vm.record(RunScope(kind: scCell, testId: depth, platform: LinuxArmKey))
      check "record=all" in source.record[^1] and "reuse=never" in source.record[^1]
      vm.setRecordMode(rmAll)
      check vm.record()
      check "record=all" in source.record[^1]
      check source.record.len == 4
      vm.dispose()
      disposeRoot()

  test "a start still sending disables every cell it covers, on every surface over the same feed":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("populated"))
      source.script.setRule(oaStartTestRun, neverAnswered())
      let tracker = newActionTracker()
      let feed = newTestRunFeed(source, testRunsScope(), tracker)
      let a = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      let b = newTestRunsVM(source, testRunsScope(), tracker = tracker, feed = feed)
      a.load()
      check a.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check b.runAbsence(bound, LinuxKey) == SendingText
      # Record waits behind the Run, and says so: never a silently inert button.
      check b.recordAbsence(bound, LinuxKey) == RecordWaitsForRunText
      check b.feed.recordWaiting(bound, LinuxKey)
      check b.cellOf(bound, LinuxKey).recordWaiting
      check b.cellOf(bound, LinuxKey).recordAbsence == RecordWaitsForRunText
      check not b.cellOf(bound, MacKey).recordWaiting
      # The open control's recording modes are Records: they wait too.
      check b.openMode(bound, LinuxKey).absence == RecordWaitsForRunText
      check b.runAbsence(bound, MacKey) == ""
      check b.runAbsence(depth, LinuxKey) == ""
      # The same request again sends nothing.
      check not b.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check source.record.len == 1
      # Answered: no longer sending.
      source.script.settle(0, ok = false, reason = "refused")
      check b.runAbsence(bound, LinuxKey) == ""
      check a.refusal.val == NotStartedPrefix & "refused"
      a.dispose()
      b.dispose()
      disposeRoot()

  test "a press on a source without actions shows failed, never sent":
    createRoot proc(disposeRoot: proc()) =
      let inner = ScriptedTestRunSource(testRunsFixture("populated"))
      let source = noActions(inner)
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      check vm.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check vm.refusal.val == NotStartedPrefix &
        "the data source 'reads only' does not provide operator actions"
      check vm.feed.runs.len == 0
      check vm.tracker.statusOf(vm.feed.runRequest([bound], [LinuxKey]).targetOf) == astFailed
      check inner.record.len == 0
      vm.dispose()
      disposeRoot()

suite "Record behind Run, and a run that ends before reaching a test":
  test "a Record pressed while its Run is being sent waits, says so, and sends nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("populated"))
      source.script.setRule(oaStartTestRun, neverAnswered())
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      let cell = vm.cellOf(bound, LinuxKey)
      check cell.recordWaiting
      check cell.recordAbsence == RecordWaitsForRunText
      check RecordWaitsForRunText.len > 0
      check not vm.canRecord(bound, LinuxKey)
      check not vm.record(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check source.record.len == 1
      # A Record being sent is not a Run: the Run's cell is only sending.
      check vm.record(RunScope(kind: scCell, testId: depth, platform: MacKey))
      check vm.cellOf(depth, MacKey).recordAbsence == SendingText
      check not vm.cellOf(depth, MacKey).recordWaiting
      # The header: its Run being sent, the same Run says it is sending and
      # the header's Record (the same tests on the same platforms) waits
      # behind it, with words; neither sends anything.
      vm.setPlatform(LinuxArmKey, false)
      vm.setPlatform(WindowsKey, false)
      check vm.runAllAbsence == ""
      check vm.recordAllAbsence == ""
      check vm.run()
      check source.record.len == 3
      check vm.runAllAbsence == SendingText
      check vm.recordAllAbsence == RecordWaitsForRunText
      check not vm.run()
      check not vm.record()
      check source.record.len == 3
      vm.dispose()
      disposeRoot()

  test "the header's Record waits behind a header Run over more platforms; a platform with no recorder keeps its reason":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("populated"))
      source.script.setRule(oaStartTestRun, neverAnswered())
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      # Every platform switched on. Windows x86-64 has no recorder, so the
      # header's Record skips it and would ask for one platform fewer than
      # the header's Run.
      check vm.enabledPlatforms == @[LinuxKey, LinuxArmKey, MacKey, WindowsKey]
      check vm.recordSkipped == @[("Windows x86-64", WindowsRecordReason)]
      check vm.runAllAbsence == ""
      check vm.recordAllAbsence == ""
      check vm.run()
      check source.record.len == 1
      check ("platform=" & WindowsKey) in source.record[0]
      check "record=none" in source.record[0]
      # The Run being sent names every test and platform the Record would:
      # the Record waits behind it, says so, and sends nothing.
      check vm.runAllAbsence == SendingText
      check vm.recordAllAbsence == RecordWaitsForRunText
      check not vm.run()
      check not vm.record()
      check source.record.len == 1
      # The cells of the platforms that record wait too. Windows x86-64 can
      # never record: its cell keeps the no-recorder reason, never the
      # waiting words, while its Run is sending.
      check vm.recordAbsence(bound, LinuxKey) == RecordWaitsForRunText
      check vm.cellOf(bound, LinuxKey).recordWaiting
      check vm.runAbsence(bound, WindowsKey) == SendingText
      check vm.recordAbsence(bound, WindowsKey) == WindowsRecordReason
      check vm.cellOf(bound, WindowsKey).recordAbsence == WindowsRecordReason
      check not vm.cellOf(bound, WindowsKey).recordWaiting
      check not vm.feed.recordWaiting(bound, WindowsKey)
      check vm.openMode(bound, WindowsKey).absence == WindowsRecordReason
      # Windows switched off: the Run still names everything the Record would.
      vm.setPlatform(WindowsKey, false)
      check vm.recordAllAbsence == RecordWaitsForRunText
      check not vm.record()
      check source.record.len == 1
      # Answered: nothing waits any more; Windows keeps its reason.
      source.script.settle(0, ok = false, reason = "refused")
      vm.setPlatform(WindowsKey, true)
      check vm.runAllAbsence == ""
      check vm.recordAllAbsence == ""
      check vm.recordAbsence(bound, LinuxKey) == ""
      check vm.recordAbsence(bound, WindowsKey) == WindowsRecordReason
      vm.dispose()
      disposeRoot()

  test "the header's Record does not wait behind a Run that leaves out one of its platforms":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("populated"))
      source.script.setRule(oaStartTestRun, neverAnswered())
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      vm.setPlatform(LinuxArmKey, false)
      # Every test on Linux x86-64, macOS arm64 and Windows x86-64.
      check vm.run()
      check vm.recordAllAbsence == RecordWaitsForRunText
      # Linux arm64 switched on: the Record now asks for a platform that Run
      # does not name, so it does not wait and is sent.
      vm.setPlatform(LinuxArmKey, true)
      check vm.recordAllAbsence == ""
      check vm.record()
      check source.record.len == 2
      check ("platform=" & LinuxArmKey) in source.record[^1]
      check ("platform=" & WindowsKey) notin source.record[^1]
      check "record=failing" in source.record[^1]
      # Its own request being sent, it says so, even once a Run naming every
      # test and platform it does is being sent too.
      check vm.recordAllAbsence == SendingText
      check vm.run()
      check source.record.len == 3
      check vm.recordAllAbsence == SendingText
      check not vm.record()
      check source.record.len == 3
      vm.dispose()
      disposeRoot()

  test "an ended run's unreached tests read not run, with why; a cancelled one's cancelled":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("populated")
      let source = vm.scripted
      source.startScript = @[
        runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
        testFinishedEvent("", LinuxX86, depth, "passed", 30),
        runFinishedEvent("", LinuxX86),
        runStartedEvent("", MacArm, "ah-executors", "pytest"),
        runFinishedEvent("", MacArm, cancelled = true)]
      source.playOnStart = true
      vm.setPlatform(LinuxArmKey, false)
      vm.setPlatform(WindowsKey, false)
      check vm.run()
      check not vm.feed.latestRun.isActive
      # The test Linux reached keeps its result; the ones it never reached
      # are not run, and say why. Never left queued.
      check vm.cellOf(depth, LinuxKey).statusWord == "passed"
      check vm.cellOf(depth, LinuxKey).statusTitle == ""
      check vm.cellOf(bound, LinuxKey).statusWord == "not run"
      check vm.cellOf(bound, LinuxKey).cell.unreached
      check vm.cellOf(bound, LinuxKey).statusTitle == UnreachedText
      # The cancelled platform keeps its own word.
      check vm.cellOf(bound, MacKey).statusWord == "cancelled"
      check vm.cellOf(bound, MacKey).statusTitle == ""
      for g in vm.groups:
        for r in g.rows:
          for c in r.cells: check c.statusWord != "queued"
      check vm.headline.startsWith("1 passed")
      check vm.runAbsence(bound, LinuxKey) == ""
      vm.dispose()
      disposeRoot()

suite "the reader's state and the keyboard":
  test "filter, query and the empty match":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("filtered")
      vm.setFilter(tfFailing)
      var names: seq[string]
      for g in vm.groups:
        for r in g.rows: names.add r.name
      check names == @["test_depth_metric_reports_each_queue", "slides"]
      vm.setFilter(tfAll)
      vm.setQuery("METRIC")
      check vm.groups.len == 1 and vm.groups[0].count == 2
      vm.setQuery("no such test")
      check vm.notice == NoMatchNotice
      vm.setQuery("")
      vm.setFilter(tfNotRun)
      check vm.groups.len == 0   # every test ran somewhere switched on
      vm.dispose()
      disposeRoot()

  test "the keyboard moves over drawn rows and cells; Enter, r and R act on them":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("populated")
      vm.scripted.script.setRule(oaStartTestRun, neverAnswered())
      vm.toggleGroup("tests/test_queue.py")
      check vm.focusables.len == 8
      vm.focusNext()
      check vm.focusRow.val == depth
      vm.focusPrevious()
      check vm.focusRow.val == depth
      vm.toggleFocused()
      check vm.rowOf(depth).open
      vm.stepCell(1)
      check vm.focusedCell == LinuxKey
      vm.stepCell(10)
      check vm.focusedCell == WindowsKey
      vm.stepCell(-10)
      check vm.focusedCell == ""
      vm.stepCell(1)
      check vm.runFocused()
      check "choices=" & depth in vm.scripted.record[^1]
      check "platform=" & LinuxKey in vm.scripted.record[^1]
      vm.stepCell(-1)
      check vm.recordFocused()
      check "record=all" in vm.scripted.record[^1]
      # Windows cannot record, and Linux is still sending the Run above.
      check vm.scripted.record[^1].count("platform=") == 2
      check ("platform=" & LinuxKey) notin vm.scripted.record[^1]
      check ("platform=" & WindowsKey) notin vm.scripted.record[^1]
      vm.dispose()
      disposeRoot()

  test "a selected test is the keyboard's row, and its folded group opens":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("selected")
      vm.toggleGroup("tests/test_flow.py")
      check vm.groups[2].folded
      let slow = relayTestId("test_slow_station_is_told_to_slow_down")
      vm.select(slow)
      check not vm.groups[2].folded
      check vm.rowOf(slow).selected and vm.rowOf(slow).focused
      vm.openLocation(depth)
      check vm.requestedFile.val == "tests/test_metrics.py:21"
      check vm.fileRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "a restart loads again and keeps what the reader set":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("finished")
      vm.setPlatform(MacKey, false)
      vm.toggleRow(depth)
      vm.setFilter(tfFailing)
      vm.restart()
      check vm.state == asReady
      check not vm.isEnabled(MacKey)
      check vm.rowOf(depth).open
      check vm.filter.val == tfFailing
      vm.dispose()
      disposeRoot()

  test "a long catalog lists every test, grouped, and folds":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("long")
      check vm.testCount == 320
      check vm.groups.len == 40
      vm.toggleGroup(vm.groups[0].file)
      check vm.focusables.len == 312
      vm.dispose()
      disposeRoot()

  test "the legend names every status, chip and backend":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("platforms")
      var terms: seq[string]
      for e in vm.legend: terms.add e.term
      for t in ["not run", "queued", "running", "passed", "failed", "skipped", "errored",
                "cancelled", "reused", NotDiscoveredText, "reprobuild", "ah-executors"]:
        check t in terms
      for e in vm.legend: check e.meaning.len > 0
      vm.dispose()
      disposeRoot()

suite "a long catalog: a read between two changes builds no row":
  # codetracer-pm issues/2026-11-23-the-tests-viewmodel-rebuilds-every-row-
  # on-each-read-so-a-long-catalog-cannot-render.md: every read of `groups`
  # (and every key press, through `focusables`) rebuilt the whole matrix and
  # merged every platform's catalog once per cell.

  test "reads and key presses over the long catalog build the rows once":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("long")
      let rows = vm.focusables
      check rows.len == 320
      let built = vm.rowBuilds
      check built == 1
      for _ in 0 ..< 5:
        discard vm.groups
        discard vm.notice
        discard vm.focusables
      for _ in 0 ..< 140: vm.focusNext()
      check vm.focusRow.val == rows[139]
      check vm.rowBuilds == built
      # The keyboard's row is drawn focused, and only it.
      var focused: seq[string]
      for g in vm.groups:
        for r in g.rows:
          if r.focused: focused.add r.testId
      check focused == @[rows[139]]
      vm.stepCell(1)
      check vm.rowOf(rows[139]).cells[0].focused
      check not vm.rowOf(rows[139]).cells[1].focused
      vm.focusPrevious()
      check not vm.rowOf(rows[139]).focused
      check vm.rowOf(rows[138]).focused
      check vm.rowBuilds == built
      vm.dispose()
      disposeRoot()

  test "140 key presses cost less than rebuilding the rows ten times":
    # The StoryBook's `TestsLongKeyboard` pressed `tests.focus-next` 140
    # times and did not finish. Measured against this host's own cost of one
    # build, so a slow or busy host moves both sides; the floor keeps a
    # scheduling stall from failing it. The loop stops at the budget, so the
    # unfixed code fails in seconds rather than after 140 rebuilds.
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("long")
      let t0 = getMonoTime()
      discard vm.groups
      let oneBuild = getMonoTime() - t0
      let budget = max(oneBuild * 10, initDuration(seconds = 2))
      let start = getMonoTime()
      var presses = 0
      while presses < 140 and getMonoTime() - start < budget:
        vm.focusNext()
        discard vm.groups
        inc presses
      check presses == 140
      vm.dispose()
      disposeRoot()

  test "each input of the rows builds them again, once, and shows the change":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      check vm.cellOf(depth, LinuxKey).open.kind == omOpenExisting
      var n = vm.rowBuilds
      template rebuiltOnce() =
        discard vm.groups
        discard vm.groups
        check vm.rowBuilds == n + 1
        n = vm.rowBuilds
      vm.shiftHeld.val = true
      rebuiltOnce()
      check vm.cellOf(depth, LinuxKey).open.kind == omRefreshAndOpen
      vm.shiftHeld.val = false
      rebuiltOnce()
      vm.placement.val = PlacementContext(policy: tdCurrentTab)
      rebuiltOnce()
      check vm.cellOf(depth, LinuxKey).openTitle ==
        "Open the recorded trace. " & vm.placement.val.placementSentence(false)
      check vm.cellOf(depth, LinuxKey).openTitle !=
        "Open the recorded trace. Opens in a new tab; Ctrl+click opens it in this tab."
      vm.setFilter(tfFailing)
      rebuiltOnce()
      vm.setFilter(tfAll)
      rebuiltOnce()
      vm.setQuery("bound")
      rebuiltOnce()
      check vm.groups.len == 1
      vm.setQuery("")
      rebuiltOnce()
      vm.toggleRow(depth)
      rebuiltOnce()
      check vm.rowOf(depth).open
      let platforms = vm.rowOf(depth).cells.len
      n = vm.rowBuilds
      vm.setPlatform(vm.rowOf(depth).cells[^1].platform, false)
      rebuiltOnce()
      check vm.rowOf(depth).cells.len == platforms - 1
      # The shared tracker: a start being sent disables the cell.
      vm.scripted.script.setRule(oaStartTestRun, neverAnswered())
      check vm.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      discard vm.groups
      check vm.rowBuilds > n
      n = vm.rowBuilds
      check vm.cellOf(bound, LinuxKey).runAbsence == SendingText
      discard vm.groups
      check vm.rowBuilds == n
      vm.dispose()
      disposeRoot()

  test "a run's event reaches the memoized rows":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      source.startScript = @[
        runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
        testStartedEvent("", LinuxX86, bound),
        testFinishedEvent("", LinuxX86, bound, "failed", 20),
        runFinishedEvent("", LinuxX86)]
      check vm.run(RunScope(kind: scCell, testId: bound, platform: LinuxKey))
      check source.playNext() and source.playNext()
      check vm.cellOf(bound, LinuxKey).cell.status == tsRunning
      let n = vm.rowBuilds
      discard vm.groups
      check vm.rowBuilds == n
      check source.playNext()
      check vm.cellOf(bound, LinuxKey).cell.status == tsFailed
      check vm.rowBuilds == n + 1
      vm.dispose()
      disposeRoot()

  test "an effect over the rows runs again when an input changes, and only then":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("long")
      var runs = 0
      var focusedRow = ""
      createEffect proc() =
        inc runs
        focusedRow = ""
        for g in vm.groups:
          for r in g.rows:
            if r.focused: focusedRow = r.testId
      let first = runs
      let rows = vm.focusables
      check runs == first
      vm.focusNext()
      check runs > first
      check focusedRow == rows[0]
      let afterPress = runs
      vm.setQuery("frame_1_")
      check runs > afterPress
      vm.dispose()
      disposeRoot()

  test "a load clears the rows before its first answer":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReload(ScriptedTestRunSource(testRunsFixture("long")))
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      check vm.testCount == 320
      let rows = vm.focusables
      check rows.len == 320
      check vm.feed.testOf(rows[0]).name.len > 0
      source.holdLater()
      vm.load()   # held: no answer yet
      check vm.state == asLoading
      check vm.testCount == 0
      check vm.groups.len == 0
      check vm.focusables.len == 0
      check vm.feed.testOf(rows[0]).name == ""
      vm.dispose()
      disposeRoot()

suite "a reload and the answers still out":
  # A changing question this feed does not have: the platforms, the runs and
  # the record are asked again by each `load`; the catalogs are asked for
  # each answer of the platforms, a new answer every time, never one asked
  # before.
  let running = relayTests()[4].id

  test "a read answered after the panel was disposed moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("running")
      source.holding.incl slTestPlatforms
      source.holding.incl slTestCatalog
      source.holding.incl slSessionTestRuns
      source.holding.incl slReviewRecord
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asLoading
      let feed = vm.feed
      let revision = feed.revision.val
      vm.dispose()
      source.holding.excl slTestCatalog
      source.heldTestPlatforms.release()
      source.heldSessionTestRuns.release()
      source.heldReviewRecords.release()
      check feed.revision.val == revision
      check feed.offers.len == 0
      check feed.runs.len == 0
      # No run is followed: its events reach no one.
      check source.inner.sendEvent(testFinishedEvent("run-2", LinuxX86, running,
                                                     "passed", 9)).len == 0
      disposeRoot()

  test "a catalog asked for a replaced load folds nothing, inside the reload's batch or after it":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slTestCatalog
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      let first = source.heldTestCatalogs.len
      check first == vm.feed.offers.len
      check first > 1
      check vm.testCount == 0
      batch proc() =
        vm.load()
        source.heldTestCatalogs.release(0)          # the first load's, in the reload's batch
      check vm.state == asReady
      check source.heldTestCatalogs.len == 2 * first
      check not vm.feed.catalogs[0].loaded
      check vm.testCount == 0
      for i in 1 ..< first: source.heldTestCatalogs.release(i)   # the first load's, after it
      for c in vm.feed.catalogs: check not c.loaded
      check vm.testCount == 0
      # The reload's own catalogs fold.
      for i in first ..< 2 * first: source.heldTestCatalogs.release(i)
      for c in vm.feed.catalogs: check c.loaded
      check vm.testCount == testsOver("populated").testCount
      vm.dispose()
      disposeRoot()

  test "an older fan's outcomes after a new fan has started fold nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slTestCatalog
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      let first = source.heldTestCatalogs.len
      vm.load()                       # a new fan, held too
      check source.heldTestCatalogs.len == 2 * first
      source.heldTestCatalogs.release(first)        # the new fan's first outcome
      check vm.feed.catalogs[0].loaded
      let revision = vm.feed.revision.val
      for i in 0 ..< first: source.heldTestCatalogs.release(i)   # every outcome of the old fan
      check vm.feed.revision.val == revision
      for i in 1 ..< first: check not vm.feed.catalogs[i].loaded
      vm.dispose()
      disposeRoot()

  test "a reload inside a batch over a source that answers at once follows each active run once":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("running")
      let shown = vm.testCount
      batch proc() = vm.load()
      check vm.state == asReady
      check vm.testCount == shown
      check vm.cellWords(running)[0] == "Linux x86-64 running"
      batch proc() =
        vm.load()
        vm.load()
      check vm.state == asReady
      check vm.testCount == shown
      check vm.scripted.sendEvent(testFinishedEvent("run-2", LinuxX86, running,
                                                    "passed", 9)) == @[pdApplied]
      check vm.cellWords(running)[0] == "Linux x86-64 passed"
      vm.dispose()
      disposeRoot()

  test "an older runs answer, in the reload's batch or after it, folds nothing and follows nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("running")
      source.holding.incl slSessionTestRuns
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asLoading
      batch proc() =
        vm.load()
        source.heldSessionTestRuns.release(0)          # the first load's, in the reload's batch
      check vm.state == asLoading
      check vm.feed.runs.len == 0
      vm.load()
      source.heldSessionTestRuns.release(1)            # the second load's, after the third
      check vm.state == asLoading
      check vm.feed.runs.len == 0
      check source.inner.sendEvent(testFinishedEvent("run-2", LinuxX86, running,
                                                     "passed", 9)).len == 0
      source.heldSessionTestRuns.release(2)
      check vm.state == asReady
      check vm.feed.runs.len == 2
      check source.inner.sendEvent(testFinishedEvent("run-2", LinuxX86, running,
                                                     "passed", 9)) == @[pdApplied]
      vm.dispose()
      disposeRoot()

  test "a failed reload, then an older answer, folds nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("running")
      source.holding.incl slTestCatalog
      source.holding.incl slReviewRecord
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      source.inner.testRunsError = "the fleet cannot be reached"
      source.holding.excl slTestCatalog
      vm.load()
      check vm.state == asError
      check vm.error == "the fleet cannot be reached"
      let revision = vm.feed.revision.val
      source.inner.testRunsError = ""
      check source.heldReviewRecords.len == 2
      source.heldTestCatalogs.release()       # the first load's catalogs
      source.heldReviewRecords.release(0)             # the first load's record
      check vm.feed.revision.val == revision
      check vm.feed.catalogs.len == 0
      check vm.feed.joined.len == 0
      check vm.state == asError
      source.heldReviewRecords.release(1)             # the failed load's own record still joins
      check vm.feed.joined.len > 0
      vm.dispose()
      disposeRoot()

  test "a reread of the runs keeps the panel ready, and its answer is folded":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("finished")
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      let headline = vm.headline
      check headline.len > 0
      source.holding.incl slSessionTestRuns
      source.inner.runs.add runningRun()
      vm.feed.refreshRuns()
      check vm.state == asReady
      check vm.headline == headline
      source.heldSessionTestRuns.release(0)
      check vm.feed.runs.len == 2
      check vm.headline == RunningHeadline
      vm.dispose()
      disposeRoot()

suite "answers out at a disposal, a failed runs read, a closed feed":
  # Each case delivers what the suite above does not: an outcome of a fan
  # still out when the panel is disposed, a runs read that fails while the
  # platforms answer, a reload started from inside a catalog's fold, and a
  # feed loaded again after `close`.

  test "a catalog answered after the panel was disposed folds nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slTestCatalog
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      check source.heldTestCatalogs.len > 1
      let feed = vm.feed
      let revision = feed.revision.val
      vm.dispose()
      source.heldTestCatalogs.release()
      check feed.revision.val == revision
      for c in feed.catalogs: check not c.loaded
      disposeRoot()

  test "a failed runs read moves no revision, and a reread that answers shows the panel ready":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("finished")
      source.holding.incl slSessionTestRuns
      let vm = newTestRunsVM(source, testRunsScope())
      var heard = 0
      discard vm.feed.listen(proc() = inc heard)
      vm.load()
      check vm.state == asLoading
      let revision = vm.feed.revision.val
      let calls = heard
      source.failRuns("the runs cannot be read")
      source.heldSessionTestRuns.release(0)
      check vm.state == asError
      check vm.error == "the runs cannot be read"
      check vm.feed.revision.val == revision
      check heard == calls
      source.failRuns("")
      vm.feed.refreshRuns()
      source.heldSessionTestRuns.release(1)
      check vm.state == asReady
      check vm.error == ""
      check vm.feed.runs.len == 1
      vm.dispose()
      disposeRoot()

  test "a reload started by a listener while a catalog answers settles on the reload's answers":
    # The listener runs when the batch that folded the first catalog ends:
    # no longer inside the fold itself (nothing outside the feed runs
    # there), but still inside that catalog's answer, before the source's
    # callback returns, so the reload re-enters the catalogs' fan-out
    # while it is delivering. The next case reaches the same point through
    # an effect over `generation`, the path that replaces `listen`.
    createRoot proc(disposeRoot: proc()) =
      let expected = testsOver("populated").testCount
      let source = testRunsFixture("populated")
      let vm = newTestRunsVM(source, testRunsScope())
      let feed = vm.feed
      var reloaded = false
      discard feed.listen(proc() =
        if not reloaded and feed.catalogs.len > 0 and feed.catalogs[0].loaded:
          reloaded = true
          feed.load())
      vm.load()
      check reloaded
      check vm.state == asReady
      check feed.catalogs.len == feed.offers.len
      for c in feed.catalogs: check c.loaded
      check vm.testCount == expected
      vm.dispose()
      disposeRoot()

  test "a reload started by an effect over the feed's data while a catalog answers settles on the reload's answers":
    # The case above, through the path that replaces `listen`: an effect
    # of the reader's own over `generation`. It runs when the batch that
    # folded the first catalog ends, which is still inside that catalog's
    # answer (the source's callback has not returned), so the reload
    # re-enters the catalogs' fan-out while it is delivering. The answers
    # still held for the first load must then fold nothing.
    createRoot proc(disposeRoot: proc()) =
      let expected = testsOver("populated").testCount
      let source = heldReads("populated")
      source.holding.incl slTestCatalog
      let vm = newTestRunsVM(source, testRunsScope())
      let feed = vm.feed
      var answering = false
      var reloads = 0
      var reloadedWhileAnswering = false
      createEffect proc() =
        discard feed.generation
        untrack proc() =
          if reloads == 0 and feed.catalogs.len > 0 and feed.catalogs[0].loaded:
            inc reloads
            reloadedWhileAnswering = answering
            feed.load()
      vm.load()
      let offered = feed.offers.len
      check offered > 1
      check source.heldTestCatalogs.len == offered
      answering = true
      source.heldTestCatalogs.release(0)
      answering = false
      check reloads == 1
      check reloadedWhileAnswering
      check source.heldTestCatalogs.len == 2 * offered
      for i in 1 ..< offered: source.heldTestCatalogs.release(i)
      for c in feed.catalogs: check not c.loaded
      for i in offered ..< 2 * offered: source.heldTestCatalogs.release(i)
      check vm.state == asReady
      check feed.catalogs.len == offered
      for c in feed.catalogs: check c.loaded
      check vm.testCount == expected
      vm.dispose()
      disposeRoot()

  test "a feed loaded again after close follows no resets":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("finished"))
      let feed = newTestRunFeed(source, testRunsScope())
      feed.load()
      check source.resetSubscribers.activeCount == 1
      feed.close()
      check source.resetSubscribers.activeCount == 0
      feed.load()
      check feed.state.val == asReady
      check source.resetSubscribers.activeCount == 0
      disposeRoot()

proc recordAgainScript(source: ScriptedTestRunSource) =
  ## The recorded run Shift+open starts on Linux: the depth test fails, its
  ## trace starts and is created, the run finishes.
  source.startScript = @[
    runStartedEvent("", LinuxX86, "reprobuild", "pytest"),
    testStartedEvent("", LinuxX86, depth),
    testFinishedEvent("", LinuxX86, depth, "failed", 20),
    traceStartedEvent("", LinuxX86, depth, "ct-pytest"),
    traceCreatedEvent("", LinuxX86, depth, SecondTraceId),
    runFinishedEvent("", LinuxX86)]

suite "the panel follows its feed's data through an effect":
  # The panel's waiting opens are checked by an effect over the feed's
  # data, owned by the panel: it runs once a write or a batch that changed
  # the data has ended, and not after the panel is disposed.

  test "a trace created inside a batch is opened once, when the batch ends":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      source.recordAgainScript()
      vm.shiftHeld.val = true
      check vm.open(depth, LinuxKey)
      check vm.waitingToOpen == 1
      for _ in 1 .. 3: check source.playNext()
      batch proc() =
        check source.playNext()   # trace-started
        check source.playNext()   # trace-created
        # Still inside the batch: the effect has not run yet.
        check vm.waitingToOpen == 1
        check vm.traceRequests.val == 0
      check vm.waitingToOpen == 0
      check vm.traceRequests.val == 1
      check vm.requestedTrace.val.reference.id == SecondTraceId
      source.playAll()
      check vm.traceRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "a panel disposed while an open waits asks nothing when its trace is created":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedTestRunSource(testRunsFixture("recorded"))
      let feed = newTestRunFeed(source, testRunsScope())
      let vm = newTestRunsVM(source, testRunsScope(), feed = feed)
      let other = newTestRunsVM(source, testRunsScope(), feed = feed)
      feed.load()
      source.recordAgainScript()
      vm.shiftHeld.val = true
      check vm.open(depth, LinuxKey)
      check vm.waitingToOpen == 1
      vm.dispose()
      # The shared feed is still open: the run's events still reach it.
      source.playAll()
      check feed.cellOf(depth, LinuxKey).trace.endsWith(SecondTraceId)
      check vm.traceRequests.val == 0
      check other.traceRequests.val == 0
      other.dispose()
      feed.close()
      disposeRoot()

suite "the deprecated listen, over an effect":
  test "a batch of changes calls a listener once, after it ends":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      let feed = vm.feed
      source.recordAgainScript()
      vm.shiftHeld.val = true
      check vm.open(depth, LinuxKey)
      var heard = 0
      var seen = -1
      let id = feed.listen(proc() =
        inc heard
        seen = feed.generation)
      let before = feed.generation
      check heard == 0   # never on registering
      batch proc() =
        check source.playNext()   # run-started
        check source.playNext()   # test-started
        check source.playNext()   # test-finished
        check heard == 0
      check heard == 1
      # Called after the batch: every change of it is folded.
      check feed.generation > before
      check seen == feed.generation
      feed.unlisten(id)
      vm.dispose()
      disposeRoot()

  test "a listener hears each event outside a batch, and nothing after unlisten":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      let feed = vm.feed
      source.recordAgainScript()
      vm.shiftHeld.val = true
      check vm.open(depth, LinuxKey)
      var heard = 0
      let id = feed.listen(proc() = inc heard)
      check heard == 0
      check source.playNext()
      check heard == 1
      check source.playNext()
      check heard == 2
      feed.unlisten(id)
      feed.unlisten(id)       # a second time: nothing
      feed.unlisten(id + 1000) # an id never given: nothing
      source.playAll()
      check heard == 2
      check vm.traceRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "a listener outlives the owner it was registered under, until unlisten":
    createRoot proc(disposeRoot: proc()) =
      let vm = testsOver("recorded")
      let source = vm.scripted
      let feed = vm.feed
      source.recordAgainScript()
      vm.shiftHeld.val = true
      check vm.open(depth, LinuxKey)
      var heard = 0
      var id = 0
      createRoot proc(disposeInner: proc()) =
        id = feed.listen(proc() = inc heard)
        disposeInner()
      check source.playNext()
      check heard == 1
      feed.unlisten(id)
      check source.playNext()
      check heard == 1
      vm.dispose()
      disposeRoot()

suite "the feed's own root, ended by close":
  # The feed's reads, its catalogs' fan-out and its deprecated listeners
  # live in a root of the feed's own, under the owner current when it was
  # made (if any); `close`, or that owner's disposal, ends it. Each case
  # holds reads out across the end and answers them after it.

  test "a feed made outside any owner and closed folds no answer that comes after":
    check getOwner().isNil
    let source = heldReads("populated")
    source.holding.incl slTestPlatforms
    source.holding.incl slTestCatalog
    source.holding.incl slSessionTestRuns
    source.holding.incl slReviewRecord
    let feed = newTestRunFeed(source, testRunsScope())
    feed.load()
    check feed.state.val == asLoading
    check source.heldTestPlatforms.len == 1
    check source.heldSessionTestRuns.len == 1
    check source.heldReviewRecords.len == 1
    let revision = feed.revision.val
    feed.close()
    source.heldTestPlatforms.release()
    source.heldSessionTestRuns.release()
    source.heldReviewRecords.release()
    check feed.revision.val == revision
    check feed.offers.len == 0
    check feed.runs.len == 0
    check feed.joined.len == 0
    # The platforms' late answer asks for no catalog.
    check source.heldTestCatalogs.len == 0
    check feed.state.val == asLoading

  test "a close while the catalogs' fan-out is out folds none of the catalogs still out":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slTestCatalog
      let feed = newTestRunFeed(source, testRunsScope())
      feed.load()
      check feed.state.val == asReady
      let offered = feed.offers.len
      check offered > 1
      check source.heldTestCatalogs.len == offered
      # One catalog answers before the close, the others after it.
      source.heldTestCatalogs.release(0)
      check feed.catalogs[0].loaded
      let tests = feed.tests.len
      check tests > 0
      let revision = feed.revision.val
      feed.close()
      for i in 1 ..< offered: source.heldTestCatalogs.release(i)
      check feed.revision.val == revision
      check feed.catalogs[0].loaded
      for i in 1 ..< offered: check not feed.catalogs[i].loaded
      check source.heldTestCatalogs.len == offered
      # What was held at the close stays readable.
      check feed.tests.len == tests
      disposeRoot()

  test "a second close does nothing, and a listener registered before hears nothing after":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slSessionTestRuns
      let feed = newTestRunFeed(source, testRunsScope())
      var heard = 0
      let id = feed.listen(proc() = inc heard)
      feed.load()
      check source.heldSessionTestRuns.len == 1
      let calls = heard
      let revision = feed.revision.val
      feed.close()
      feed.close()
      source.heldSessionTestRuns.release()
      check feed.revision.val == revision
      check feed.runs.len == 0
      check heard == calls
      feed.unlisten(id)     # after close: nothing
      feed.unlisten(id)
      let late = feed.listen(proc() = inc heard)
      check late != id
      feed.unlisten(late)
      feed.load()           # after close: asks nothing
      check source.heldSessionTestRuns.len == 1
      check heard == calls
      # The owner's disposal after the closes ends nothing more.
      disposeRoot()
      check feed.revision.val == revision

  test "a panel that owned its feed, disposed with a read out: nothing folds, and a load after asks and clears nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("finished")
      let vm = newTestRunsVM(source, testRunsScope())
      vm.load()
      check vm.state == asReady
      let feed = vm.feed
      let runs = feed.runs.len
      let offers = feed.offers.len
      check runs > 0
      check offers > 0
      source.holding.incl slTestPlatforms
      source.holding.incl slSessionTestRuns
      feed.refreshRuns()
      check source.heldSessionTestRuns.len == 1
      let revision = feed.revision.val
      vm.dispose()
      source.heldSessionTestRuns.release()
      check feed.revision.val == revision
      feed.load()
      check source.heldTestPlatforms.len == 0
      check source.heldSessionTestRuns.len == 1
      check feed.runs.len == runs
      check feed.offers.len == offers
      check feed.revision.val == revision
      check feed.state.val == asReady
      disposeRoot()

  test "a feed made under a host's root ends with it, its subscriptions cancelled":
    let source = ScriptedTestRunSource(testRunsFixture("finished"))
    var feed: TestRunFeed
    createRoot proc(disposeHost: proc()) =
      feed = newTestRunFeed(source, testRunsScope())
      feed.load()
      check feed.state.val == asReady
      check source.resetSubscribers.activeCount == 1
      disposeHost()
    check source.resetSubscribers.activeCount == 0
    let runs = feed.runs.len
    check runs > 0
    feed.load()
    check feed.runs.len == runs
    check feed.state.val == asReady
    check source.resetSubscribers.activeCount == 0

  test "a start confirmed after the close reads the runs no more, and one pressed after it is still sent":
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated", sending = true)
      source.inner.script.setRule(oaStartTestRun, neverAnswered())
      let feed = newTestRunFeed(source, testRunsScope())
      feed.load()
      check feed.state.val == asReady
      source.holding.incl slSessionTestRuns
      # Before the close, a confirmed start reads the session's runs again.
      check feed.submit(feed.runRequest([bound], [LinuxKey]))
      source.inner.script.settle(0, ok = true)
      check source.heldSessionTestRuns.len == 1
      var answered = 0
      check feed.submit(feed.runRequest([depth], [LinuxKey]),
                        proc(entry: TrackedAction) = inc answered)
      feed.close()
      # The tracker is the host's, shared with other surfaces: a start
      # pressed after the close is still sent.
      check feed.submit(feed.runRequest([depth], [MacKey]),
                        proc(entry: TrackedAction) = inc answered)
      check source.inner.script.record.len == 3
      let revision = feed.revision.val
      source.inner.script.settle(0, ok = true)
      source.inner.script.settle(0, ok = true)
      check answered == 2
      # Neither confirmation reads the runs again, and nothing moves.
      check source.heldSessionTestRuns.len == 1
      check feed.revision.val == revision
      disposeRoot()

  test "a close ends the deprecated listeners: a revision moved after it calls none":
    # A closed feed's own data never changes again, so its `revision` (a
    # public signal) is moved by hand here: the only way to see that the
    # listeners' roots ended with the close rather than outliving it, and
    # that a listener registered after the close was never made.
    createRoot proc(disposeRoot: proc()) =
      let feed = newTestRunFeed(ScriptedTestRunSource(testRunsFixture("finished")),
                                testRunsScope())
      var before, after = 0
      discard feed.listen(proc() = inc before)
      feed.load()
      check before > 0
      let heard = before
      feed.close()
      discard feed.listen(proc() = inc after)
      feed.revision.val = feed.revision.val + 1
      check before == heard
      check after == 0
      disposeRoot()

suite "readiness marks":
  test "the feed's readiness marks, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var marks: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let source = heldReads("populated")
      source.holding.incl slTestPlatforms
      source.holding.incl slTestCatalog
      source.holding.incl slSessionTestRuns
      source.holding.incl slReviewRecord
      let vm = newTestRunsVM(source, testRunsScope())
      check vm.readiness == vm.feed.readiness
      vm.load()
      clock.advance(10)
      marks.add vm.readiness.completeAt("test-platforms")   # -1: not yet
      source.heldTestPlatforms.release(0)
      marks.add vm.readiness.completeAt("test-platforms")   # 10
      marks.add vm.readiness.firstAt("test-catalogs")       # -1: none yet
      clock.advance(5)
      source.heldTestCatalogs.release(0)
      marks.add vm.readiness.firstAt("test-catalogs")       # 15
      marks.add vm.readiness.completeAt("test-catalogs")    # -1: one of several
      source.heldTestCatalogs.release()   # the first again: dropped, already answered
      marks.add vm.readiness.completeAt("test-catalogs")    # 15
      clock.advance(5)
      source.heldSessionTestRuns.release(0)
      source.heldReviewRecords.release(0)
      marks.add vm.readiness.completeAt("test-runs")        # 20
      marks.add vm.readiness.completeAt("test-record")      # 20
      # A reload starts them again; a replaced load's answer and a failure
      # mark nothing.
      vm.load()
      vm.load()
      source.heldTestPlatforms.release(1)       # the replaced load's
      marks.add vm.readiness.completeAt("test-platforms")   # -1
      source.inner.testRunsError = "the fleet cannot be reached"
      source.heldTestPlatforms.release(2)
      source.heldSessionTestRuns.release(2)
      marks.add vm.readiness.completeAt("test-platforms")   # -1: failed
      marks.add vm.readiness.completeAt("test-runs")        # -1: failed
      vm.dispose()
      disposeRoot()
    check marks == @[-1'i64, 10, -1, 15, -1, 15, 20, 20, -1, -1, -1]

suite "no transport":
  test "the test-run and trace modules import no transport":
    const dir = currentSourcePath().parentDir.parentDir /
      "src/nim_agents_isonim_viewmodels/agent_harbor"
    const modules = block:
      var found: seq[(string, string)]
      for name in ["test_run_feed.nim", "test_runs_vm.nim", "trace_opener_vm.nim",
                   "trace_placement.nim", "synthetic_test_runs.nim", "scripted_actions.nim"]:
        found.add (name, staticRead(dir / name))
      found
    const Transports = ["httpclient", "asynchttpserver", "asyncnet", "net",
                        "nativesockets", "nim_agent_harbor", "websocket", "jsfetch"]
    proc imports(text: string): seq[string] =
      for line in text.splitLines:
        let l = line.strip
        if l.startsWith("import ") or l.startsWith("from "):
          for w in l.split({' ', ',', '/', '[', ']', '.'}):
            if w in Transports: result.add l
    check imports("import std/[json, httpclient]").len == 1   # the scan sees one
    for (name, text) in modules:
      checkpoint name
      check text.len > 0
      check imports(text).len == 0
