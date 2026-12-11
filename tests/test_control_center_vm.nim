## The control center's viewmodel (`ControlCenterVM`) and the gaze mark's
## (`GazeStatusVM`), native and JS: the Initiatives panel, the launch form
## and the waiting sessions composed over one source; a launch through the
## chosen initiative's manager, its notice, the session its answer names
## opening as a tab, and that session joining the initiative as `queued`
## with the frame that introduces it; loading, error
## and an empty fleet; opening a waiting session; disposal; and the gaze
## mark's words, tooltip, pause key and the composer following it. Also the
## one listing per source (`FleetListing`) that the session tab strip, the
## initiative tab bar, the fleet list and the control center read when a host
## composes them over one source: one listing request for their loads, each
## surface's own slice, loading and failure, disposal of one surface, a
## reset, who owns and ends the listing, disposal of the owner root, one
## resume subscription for every surface, the listing's reader side, and
## (natively) that surfaces made and disposed over one listing are freed.
##
## No test doubles beyond the seams' own implementations: a
## `TimelineDataSource` (a snapshot source whose fleet-frame stream sends what
## the test sends), the pending and failing sources, a `HostFedDataSource`
## (a window's source, which answers a listing only when its host delivers
## one, so a test can answer a load late; fed the repository's synthetic
## fleet, `fixtures/agent-harbor/fleet/`), the shared stand-in source
## (`newStandInDataSource`, in front of the `TimelineDataSource`, holding
## each listing request until the test releases it), a `PlaybackDataSource`
## (the one source here that sends resumes), a `ScriptedRouter` and a
## `ScriptedActionSource`, which records every action as `$action` writes it
## and answers from its script -- what the prototype's stories use, because
## the prototypes never write to a server. Every expectation is written out
## by hand. The data is invented (an upload service's reliability work).

import std/[json, strutils, unittest]
import isonim/core/[owner, signals, computation]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source

const
  Dot = " \xC2\xB7 "
  Notice = "Started on server-a" & Dot & "executor exec-7" & Dot & "session 5ca1ab1e"
  Now = 1_000_000_000'i64
  Minute = 60_000'i64

proc session(id, title, planId: string; status = fsRunning; waits = "";
             minutesAgo = 1): FleetSession =
  FleetSession(id: id, prompt: title, name: title, status: status, rawStatus: $status,
               createdAtMs: Now - 90 * Minute, startedAtMs: Now - 90 * Minute,
               updatedAtMs: Now - int64(minutesAgo) * Minute,
               awaitingInput: waits.len > 0, awaitingInputSource: waits,
               planId: planId)

proc initiative(id, title, manager: string; sessionIds: seq[string]): Initiative =
  var progress = MilestoneFileProgress(path: "milestones/" & id & ".org", title: title,
    milestones: @[MilestoneDetail(id: "M1", title: "First", status: "completed"),
                  MilestoneDetail(id: "M2", title: "Second", status: "in_progress")])
  progress.summarize()
  Initiative(id: id, title: title, manager: manager, sessionIds: sessionIds,
             progress: progress)

proc fleet(): TimelineDataSource =
  result = newTimelineDataSource(@[], label = "test fleet")
  result.snapshot = FleetSnapshot(capturedAtMs: Now, sessions: @[
    session("s-retry", "Retry uploads with jitter", "reliability"),
    session("s-asks-late", "Pick the retry budget", "reliability",
            waits = "s-asks-late:native-question:1", minutesAgo = 3),
    session("s-asks-early", "Choose the chunk size", "throughput",
            waits = "s-asks-early:native-question:1", minutesAgo = 20),
    session("s-idle", "Write the changelog", "", waits = "claude-stop-hook",
            minutesAgo = 40),
    session("s-done", "Answer a question", "", status = fsCompleted, minutesAgo = 50)])
  result.initiatives = @[
    initiative("reliability", "Upload reliability", "mgr-reliability",
               @["s-retry", "s-asks-late"]),
    initiative("throughput", "Upload throughput", "mgr-throughput", @["s-asks-early"])]

var actions: ScriptedActionSource

proc router(): ScriptedRouter =
  result = newScriptedRouter("test router")
  result.decideByDefault(RoutingDecision(target: tkManager, reason: "fleet work"))

proc center(source: AgentHarborDataSource): ControlCenterVM =
  actions = newScriptedActionSource("test actions")
  actions.script.setRule(oaLaunchTask, confirmedWith(Notice))
  result = newControlCenterVM(source, router(), actions, planDate = "2026-11-17")
  result.load()

proc waitingIds(vm: ControlCenterVM): seq[string] =
  for row in vm.waiting: result.add row.item.id

proc fill(vm: ControlCenterVM; text: string) =
  ## A launch the form accepts.
  vm.composer.setText(text)
  vm.composer.updateLaunch(LaunchOptions(repository: "upload-service",
                                         agents: @["Claude"], openIn: oiNewTab))

suite "composed over one source":
  test "the initiatives, the launch form and the waiting sessions":
    let vm = center(fleet())
    check vm.state == asReady
    check vm.initiatives.rows.len == 2
    check vm.mode == lmTask
    check vm.composer.showsForm                     # before anything is typed
    check vm.composer.chosenIntent == riLaunchTask
    # On a question first, the longest waiting first; then ended turns; never
    # a running or completed session.
    check vm.waitingIds == @["s-asks-early", "s-asks-late", "s-idle"]
    let first = vm.waiting[0]
    check first.item.initiativeTitle == "Upload throughput"
    check first.words == "needs input, progress unknown"
    check first.words == first.item.pie.label
    check first.item.pie.role == prWarning
    check vm.waiting[2].item.attention == saIdle
    check vm.isEmptyFleet == false
    vm.dispose()

  test "the launch choices: no initiative, then the panel's initiatives":
    let vm = center(fleet())
    var titles: seq[string]
    for c in vm.launchChoices: titles.add c.title
    check titles[0] == "No initiative"
    check titles.len == 3
    check "Upload reliability" in titles and "Upload throughput" in titles
    check vm.launchChoices[0].chosen
    vm.dispose()

  test "the layout rule":
    let vm = center(fleet())
    check vm.layoutFor(1440) == clTwoColumns
    check vm.layoutFor(480) == clOneColumn
    vm.narrowBelow = 100                            # cells, in a terminal
    check vm.layoutFor(95) == clOneColumn
    check vm.layoutFor(180) == clTwoColumns
    vm.dispose()

suite "launching":
  test "a task for an initiative goes through its manager, with its notice":
    let source = fleet()
    let vm = center(source)
    vm.chooseInitiative("reliability")
    check vm.launchForTitle == "Upload reliability"
    check vm.launchChoices[0].chosen == false
    vm.fill("Add a 503 retry test")
    var o = vm.composer.launch
    o.branch = "test/503-retry"
    vm.composer.updateLaunch(o)
    check vm.composer.showsForm
    check vm.composer.canSend
    vm.composer.submit()
    check actions.record.len == 1
    check actions.record[0].startsWith("launch-task session=mgr-reliability")
    check vm.launchNotice == (Notice, false, false)
    # The form is ready for the next launch, the answer kept under it.
    check vm.composer.phase == cpComposing
    check vm.composer.text == ""
    check vm.composer.showsForm and vm.composer.optionsOpen.val
    check vm.composer.launch.branch == ""           # the launch's own name goes
    check vm.composer.launch.repository == "upload-service"  # where to, stays
    check vm.recent.len == 1
    check recentLine(vm.recent[0]) == "Manager of Upload reliability" & Dot & Notice
    # The server reports the new session: it joins its initiative, queued.
    let launched = session("s-new", "Add a 503 retry test", "reliability", status = fsQueued)
    discard source.sendFrame(FleetFrame(kind: ffSession, session: launched))
    var queued = false
    for row in vm.initiatives.rows:
      if row.id == "reliability":
        for item in row.sessions:
          if item.id == "s-new": queued = item.attention == saQueued
    check queued
    check "s-new" notin vm.waitingIds               # queued does not wait
    vm.dispose()

  test "after a launch, the next one starts in either mode, its form open":
    let vm = center(fleet())
    vm.newInitiative()
    vm.composer.setText("Uploads survive a hub restart")
    vm.composer.updateInitiative(NewInitiativeForm(goal: "Uploads survive a hub restart"))
    actions.script.setRule(oaStartInitiative, confirmedWith("Plan started"))
    vm.composer.submit()
    check vm.composer.phase == cpComposing          # ready for the next one
    check vm.launchNotice.line == "Plan started"
    vm.newTask()
    check vm.composer.phase == cpComposing
    check vm.composer.text == ""
    check vm.mode == lmTask
    check vm.composer.optionsOpen.val
    check vm.recent.len == 1                        # the launch is kept
    vm.composer.optionsOpen.val = false
    vm.newTask()                                    # the mode already pressed
    check vm.composer.optionsOpen.val
    vm.dispose()

  test "no initiative: the server starts it; an unknown initiative is refused":
    let vm = center(fleet())
    vm.chooseInitiative("no-such-plan")
    check vm.launchFor.val == ""
    vm.fill("Run the upload benchmarks")
    vm.composer.submit()
    check actions.record[0].startsWith("launch-task ")
    check "session=" notin actions.record[0]        # no manager session
    check recentLine(vm.recent[0]) == "Agent Harbor" & Dot & Notice
    vm.dispose()

  test "New initiative, a failed launch, and a launch still waiting":
    let vm = center(fleet())
    vm.newInitiative()
    check vm.mode == lmInitiative
    check vm.composer.optionsOpen.val
    vm.newTask()
    check vm.mode == lmTask
    actions.script.setRule(oaLaunchTask, failedWith("Agent Harbor answered 503"))
    vm.fill("Add a 504 retry test")
    vm.composer.submit()
    check vm.launchNotice == ("Could not launch: Agent Harbor answered 503", true, false)
    check vm.composer.text == "Add a 504 retry test"  # kept, to try again
    check vm.composer.canSend
    actions.script.setRule(oaLaunchTask, neverAnswered())
    vm.fill("Add a 502 retry test")
    vm.composer.submit()
    check vm.launchNotice.pending
    check vm.composer.chosenIntent == riLaunchTask  # the mode stands
    vm.dispose()

  test "a launch in flight locks the form until Agent Harbor answers":
    let vm = center(fleet())
    vm.chooseInitiative("reliability")
    actions.script.setRule(oaLaunchTask, neverAnswered())
    check not vm.launching
    vm.fill("Add a 429 retry test")
    vm.composer.submit()
    check vm.launching
    check vm.launchNotice == ("Launching\xE2\x80\xA6", false, true)
    check not vm.composer.canSend                   # Launch is busy
    check vm.composer.optionsOpen.val               # the form stays drawn
    # Locked: the initiative, the mode, the text and the options stay.
    vm.chooseInitiative("throughput")
    check vm.launchFor.val == "reliability"
    check vm.launchForTitle == "Upload reliability"
    vm.newInitiative()
    check vm.mode == lmTask
    vm.composer.setText("something else")
    check vm.composer.text == "Add a 429 retry test"
    vm.composer.updateLaunch(LaunchOptions(repository: "elsewhere"))
    check vm.composer.launch.repository == "upload-service"
    # Answered (a failure): unlocked, the instruction back in the field.
    actions.script.settle(0, false, "Agent Harbor answered 503")
    check not vm.launching
    check vm.launchNotice == ("Could not launch: Agent Harbor answered 503", true, false)
    check vm.composer.text == "Add a 429 retry test"
    check vm.composer.canSend
    vm.chooseInitiative("throughput")
    check vm.launchFor.val == "throughput"
    vm.dispose()

suite "a launch whose answer is lost":
  # Agent Harbor makes the task, and the connection fails before its answer
  # comes back: the scripted source accepts the launch and drops its answer.
  const Lost = "the connection closed before Agent Harbor answered"

  test "the lock ends with Not confirmed, and Retry sends it under the same request id":
    let source = fleet()
    let vm = center(source)
    vm.chooseInitiative("reliability")
    actions.script.setRule(oaLaunchTask, answerLost(Lost, Notice, sessions = @["s-new"]))
    vm.fill("Add a 408 retry test")
    vm.composer.submit()
    check actions.record.len == 1
    check actions.keys.len == 1
    check actions.keys[0].len > 0                   # every write carries a request id
    check not vm.launching                          # the lock ends
    check vm.launchNotice == ("Not confirmed: " & Lost, true, false)
    check vm.requests.val == 0                      # no session is known to open
    check vm.composer.text == "Add a 408 retry test"  # what was launched, to send again
    check vm.composer.canSend
    check vm.canRetry
    # Retry: the same launch under the same request id, so Agent Harbor answers
    # with the task it already made rather than making a second.
    check vm.retry()
    check actions.record.len == 2
    check actions.record[1] == actions.record[0]
    check actions.keys[1] == actions.keys[0]
    check not vm.launching
    check vm.launchNotice == (Notice, false, false)
    check vm.requestedSession.val == "s-new"        # the task's session opens
    check vm.requests.val == 1
    check not vm.canRetry
    check not vm.retry()
    check actions.record.len == 2
    check vm.composer.text == ""                    # ready for the next launch
    check vm.recent.len == 1
    check recentLine(vm.recent[0]) == "Manager of Upload reliability" & Dot & Notice
    vm.dispose()

  test "the launch's id is kept when it is pressed again, and a changed launch is a new one":
    let vm = center(fleet())
    actions.script.setRule(oaLaunchTask, answerLost(Lost))
    vm.fill("Add a 408 retry test")
    vm.composer.submit()
    check vm.canRetry
    # Launch pressed again on the same form is the same write: its id is kept.
    vm.composer.submit()
    check actions.keys.len == 2
    check actions.keys[1] == actions.keys[0]
    check vm.launchNotice == ("Launched", false, false)
    # Lost again, then changed before it is sent: a new launch, a new id, and
    # no Retry for the one the form no longer holds.
    actions.script.setRule(oaLaunchTask, answerLost(Lost))
    vm.fill("Add a 409 retry test")
    vm.composer.submit()
    check vm.canRetry
    vm.composer.setText("Add a 410 retry test")
    check not vm.canRetry
    check not vm.retry()
    actions.script.setRule(oaLaunchTask, confirmedWith(Notice))
    vm.composer.submit()
    check actions.keys.len == 4
    check actions.keys[3] notin actions.keys[0 .. 2]
    check vm.launchNotice == (Notice, false, false)
    vm.dispose()

  test "a lost answer while the launch waits ends the lock too":
    let vm = center(fleet())
    actions.script.setRule(oaLaunchTask, neverAnswered())
    vm.fill("Add a 429 retry test")
    vm.composer.submit()
    check vm.launching
    actions.script.loseAnswer(0, "no answer within 30 s")
    check not vm.launching
    check vm.launchNotice == ("Not confirmed: no answer within 30 s", true, false)
    check vm.canRetry
    vm.dispose()

  test "control: an answered launch opens its session, confirmed at once under an id of its own":
    let source = fleet()
    let vm = center(source)
    # Agent Harbor answers with the task it made, naming its session.
    actions.script.setRule(oaLaunchTask, confirmedWith(Notice, sessions = @["s-new"]))
    vm.chooseInitiative("reliability")
    vm.fill("Add a 503 retry test")
    vm.composer.submit()
    check not vm.launching
    check vm.launchNotice == (Notice, false, false)
    check not vm.canRetry
    # It opens as a tab: the host is asked for the session the answer names.
    check vm.requestedSession.val == "s-new"
    check vm.requests.val == 1
    # Its session comes with the frame that introduces it, in its initiative.
    let launched = session("s-new", "Add a 503 retry test", "reliability", status = fsQueued)
    discard source.sendFrame(FleetFrame(kind: ffSession, session: launched))
    var queued = false
    for row in vm.initiatives.rows:
      if row.id == "reliability":
        for item in row.sessions:
          if item.id == "s-new": queued = item.attention == saQueued
    check queued
    # An answer that names no session opens none.
    actions.script.setRule(oaLaunchTask, confirmedWith(Notice))
    vm.fill("Add a 504 retry test")
    vm.composer.submit()
    check actions.keys.len == 2
    check actions.keys[0].len > 0 and actions.keys[1].len > 0
    check actions.keys[1] != actions.keys[0]        # a new launch, a new id
    check vm.requests.val == 1
    vm.dispose()

suite "states":
  test "loading and error come from the source":
    let loading = center(newPendingDataSource("waiting"))
    check loading.state == asLoading
    check loading.waiting.len == 0
    loading.dispose()
    let failing = center(newFailingDataSource("GET /api/v1/initiatives failed", "down"))
    check failing.state == asError
    check failing.error == "GET /api/v1/initiatives failed"
    check not failing.isEmptyFleet                  # an error is not an empty fleet
    failing.dispose()

  test "an empty fleet":
    let vm = center(newSnapshotDataSource(FleetSnapshot(capturedAtMs: Now), "empty"))
    check vm.isEmptyFleet
    check vm.waiting.len == 0
    check vm.launchChoices.len == 1
    vm.dispose()

suite "the waiting sessions follow the source":
  test "a session comes to wait, one is answered, and the reader is told":
    let source = fleet()
    let vm = center(source)
    var seen = 0
    createRoot proc(dispose: proc()) =
      createEffect proc() =
        discard vm.waiting
        inc seen
    let before = seen
    var asks = session("s-retry", "Retry uploads with jitter", "reliability",
                       waits = "s-retry:native-question:1", minutesAgo = 0)
    discard source.sendFrame(FleetFrame(kind: ffSession, session: asks))
    check seen > before
    check vm.waitingIds == @["s-asks-early", "s-asks-late", "s-retry", "s-idle"]
    check vm.resume(ResumeEvent(sessionId: "s-asks-early", atMs: Now + Minute))
    check vm.waitingIds == @["s-asks-late", "s-retry", "s-idle"]
    vm.dispose()

  test "opening a waiting session asks the host for its tab":
    let vm = center(fleet())
    vm.openSession("s-asks-late")
    check vm.requestedSession.val == "s-asks-late"
    check vm.requests.val == 1
    vm.openSession("")
    check vm.requests.val == 1
    vm.dispose()

  test "the keys walk the waiting list and open the row they are on":
    let vm = center(fleet())
    check vm.moveFocus(1)
    check vm.focused.val == "s-asks-early"
    check vm.moveFocus(1)
    check vm.moveFocus(1)
    check vm.focused.val == "s-idle"
    check vm.moveFocus(1)                           # wraps
    check vm.focused.val == "s-asks-early"
    check vm.moveFocus(-1)
    check vm.focused.val == "s-idle"
    check vm.openFocused()
    check vm.requestedSession.val == "s-idle"
    # The focused session stops waiting: Enter opens the first that does.
    check vm.resume(ResumeEvent(sessionId: "s-idle", atMs: Now + Minute))
    check vm.openFocused()
    check vm.requestedSession.val == "s-asks-early"
    vm.dispose()
    let empty = center(newSnapshotDataSource(FleetSnapshot(capturedAtMs: Now), "empty"))
    check not empty.moveFocus(1)
    check not empty.openFocused()
    empty.dispose()

  test "disposed: a late frame moves nothing":
    let source = fleet()
    let vm = center(source)
    vm.dispose()
    let r = vm.revision.val
    discard source.sendFrame(FleetFrame(kind: ffSession,
      session: session("s-late", "Late", "reliability", waits = "x:native-question:1")))
    check vm.revision.val == r
    check vm.feeds.lateEvents == 0 or vm.feeds.frames.closed

  test "a listing for a replaced load or a disposed control center moves nothing":
    # Each load is answered when the test says, as a slow host would. Every
    # `load` asks for the listing once (the Initiatives panel's, which the
    # waiting list reads); each round's answer goes to it.
    const sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
    const asksFirst = "c43bad2a-276d-40d4-a1e5-19fa40e9e482"
      ## The fixture's first session, which waits on a question.
    let all = parseJson(sessionsJson)["items"]
    let firstOnly = %*[all[0]]
    var asked: seq[int]
    let source = newHostFedDataSource(proc(loadId, pageSize: int) = asked.add loadId)
    proc answer(round: openArray[int]; items: JsonNode): bool =
      result = true
      for loadId in round:
        if not source.deliver(HostMessage(kind: hmFleet, loadId: loadId, ok: true,
            text: $(%*{"items": items, "total": items.len}))): result = false
    let vm = center(source)
    vm.load()
    check asked.len == 2
    # The first load was replaced: its listing is void.
    check answer(asked[0 .. 0], firstOnly)
    check vm.waitingIds.len == 0
    check vm.revision.val == 0
    check answer(asked[1 .. 1], all)
    let waiting = vm.waitingIds
    check asksFirst in waiting
    check waiting.len >= 5
    # Disposed with a load out: its listing, when it comes, moves nothing.
    vm.load()
    check asked.len == 3
    let r = vm.revision.val
    vm.dispose()
    check answer(asked[2 .. 2], firstOnly)
    check vm.revision.val == r
    check vm.waitingIds == waiting

  test "the waiting list's readiness marks, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    const sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
    let all = parseJson(sessionsJson)["items"]
    var asked: seq[int]
    let source = newHostFedDataSource(proc(loadId, pageSize: int) = asked.add loadId)
    let vm = center(source)
    clock.advance(50)
    check vm.readiness.completeAt("waiting") == -1
    for loadId in asked:
      discard source.deliver(HostMessage(kind: hmFleet, loadId: loadId, ok: true,
        text: $(%*{"items": all, "total": all.len})))
    check vm.readiness.firstAt("waiting") == 50
    check vm.readiness.completeAt("waiting") == 50
    check vm.initiatives.readiness.completeAt("initiative-sessions") == 50
    vm.dispose()

suite "one listing for the control center and its Initiatives panel":
  # The waiting list is taken from the panel's listing: one load of the
  # control center asks the source for the listing once, one subscription
  # follows its frames, and a frame or resume folds into the one set of
  # sessions both read. The stand-in holds the listing so each request can
  # be counted and answered when the test says.

  proc heldFleet(): StandInDataSource =
    let f = fleet()
    newStandInDataSource(standInSourceParams(f.initiatives, f.snapshot,
                                             label = "held fleet",
                                             holding = {slFleet}))

  proc row(vm: ControlCenterVM; id: string): InitiativeRow =
    for r in vm.initiatives.rows:
      if r.id == id: return r

  proc attentionOf(r: InitiativeRow; session: string): SessionAttention =
    for item in r.sessions:
      if item.id == session: return item.attention
    raise newException(KeyError, "no session " & session & " in " & r.id)

  test "a load asks for the listing once, a reload once more":
    let source = heldFleet()
    let vm = center(source)
    check source.heldFleet.len == 1
    check vm.waitingIds.len == 0
    vm.load()
    check source.heldFleet.len == 2
    # The first request was replaced; the reload's answer fills both the
    # waiting list and the panel's rows.
    source.heldFleet.answer(0, source.snapshot)
    check vm.waitingIds.len == 0
    source.heldFleet.answer(1, source.snapshot)
    check vm.waitingIds == @["s-asks-early", "s-asks-late", "s-idle"]
    check vm.row("reliability").attentionOf("s-asks-late") == saNeedsInput
    check source.heldFleet.pending == 0
    vm.dispose()

  test "one answer marks the waiting list and the panel's sessions, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let source = heldFleet()
    let vm = center(source)
    clock.advance(30)
    check source.heldFleet.len == 1
    check vm.readiness.completeAt("waiting") == -1
    source.heldFleet.answer(source.heldFleet.high, source.snapshot)
    check vm.readiness.firstAt("waiting") == 30
    check vm.readiness.completeAt("waiting") == 30
    check vm.initiatives.readiness.completeAt("initiative-sessions") == 30
    # A reload starts both again; its answer marks both at its own time.
    vm.load()
    clock.advance(20)
    check source.heldFleet.len == 2
    check vm.readiness.completeAt("waiting") == -1
    source.heldFleet.answer(source.heldFleet.high, source.snapshot)
    check vm.readiness.completeAt("waiting") == 20
    check vm.initiatives.readiness.completeAt("initiative-sessions") == 20
    vm.dispose()

  test "one subscription to the frames; a frame or resume moves both lists":
    let source = fleet()
    let vm = center(source)
    check source.frameSubscribers.activeCount == 1
    # A frame the host hands the control center reaches the panel's row.
    let asks = session("s-retry", "Retry uploads with jitter", "reliability",
                       waits = "s-retry:native-question:1", minutesAgo = 0)
    check vm.applyFleetFrame(FleetFrame(kind: ffSession, session: asks))
    check "s-retry" in vm.waitingIds
    check vm.row("reliability").attentionOf("s-retry") == saNeedsInput
    # So does a resume.
    check vm.resume(ResumeEvent(sessionId: "s-asks-early", atMs: Now + Minute))
    check "s-asks-early" notin vm.waitingIds
    check vm.row("throughput").attentionOf("s-asks-early") != saNeedsInput
    # A frame the source sends is folded once and shows in both.
    let late = session("s-late", "Pick a backoff", "throughput",
                       waits = "s-late:native-question:1", minutesAgo = 0)
    discard source.sendFrame(FleetFrame(kind: ffSession, session: late))
    check "s-late" in vm.waitingIds
    check vm.row("throughput").attentionOf("s-late") == saNeedsInput
    vm.dispose()
    check source.frameSubscribers.activeCount == 0

  test "a source's reset reloads the listing once":
    var asked: seq[int]
    let source = newHostFedDataSource(proc(loadId, pageSize: int) = asked.add loadId)
    let vm = center(source)
    check asked.len == 1
    const sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
    let all = parseJson(sessionsJson)["items"]
    check source.deliver(HostMessage(kind: hmFleet, loadId: asked[0], ok: true,
      text: $(%*{"items": all, "total": all.len})))
    check vm.waitingIds.len >= 5
    discard source.deliver(HostMessage(kind: hmFrame, stream: hsLifecycle,
      event: "resync", data: $(%*{"cursor": "e2-0", "reason": "no_cursor"})))
    check asked.len == 2
    check vm.waitingIds.len == 0                    # until the reload answers
    check vm.readiness.completeAt("waiting") == -1  # started again
    check source.deliver(HostMessage(kind: hmFleet, loadId: asked[1], ok: true,
      text: $(%*{"items": all, "total": all.len})))
    check vm.waitingIds.len >= 5
    check vm.readiness.completeAt("waiting") >= 0
    vm.dispose()

suite "one listing per source for every surface":
  # A host that shows the session tab strip, the initiative tab bar, the
  # fleet list and the control center over one source makes one listing
  # (`newFleetListing`) and gives it to each. The stand-in source stands in
  # front of the test fleet (a `TimelineDataSource`, whose frame stream
  # sends what the test sends) and holds every listing request, so each one
  # is counted and answered when the test says.

  proc heldListing(failing: set[StandInLoad] = {}): (StandInDataSource, TimelineDataSource) =
    let timeline = fleet()
    let source = newStandInDataSource(standInSourceParams(label = "held listing",
      holding = {slFleet}, failing = failing, failure = "GET /api/v1/sessions failed",
      over = timeline))
    (source, timeline)

  proc ids(items: seq[SessionItem]): seq[string] =
    for item in items: result.add item.id

  proc rowIds(vm: FleetSnapshotVM): seq[string] =
    for row in vm.rows: result.add row.id

  proc centerOver(listing: FleetListing): ControlCenterVM =
    actions = newScriptedActionSource("test actions")
    newControlCenterVM(listing, router(), actions, planDate = "2026-11-17")

  const launchOrder = @["s-asks-early", "s-asks-late", "s-done", "s-idle", "s-retry"]
    ## The test fleet's sessions all started at one moment, so launch order
    ## falls back to their ids.

  test "composed over one listing, the surfaces' loads ask the source once":
    let (source, timeline) = heldListing()
    let listing = newFleetListing(source)
    let strip = newSessionTabStripVM(listing)
    let bar = newInitiativeTabStripVM(listing)
    let list = newFleetSnapshotVM(listing)
    let center = centerOver(listing)
    check source.heldFleet.len == 0               # nothing until a load
    strip.load()
    bar.load()
    list.load()
    center.load()
    check source.heldFleet.len == 1
    check strip.state.val == asLoading
    check bar.state.val == asLoading
    check list.state.val == asLoading
    check listing.readerCount == 4
    # One subscription to the frames and one to the resets for the four.
    check timeline.frameSubscribers.activeCount == 1
    source.heldFleet.release(0)
    check strip.state.val == asReady and list.state.val == asReady
    check bar.state.val == asReady and center.state == asReady
    check strip.tabs.ids == launchOrder
    check list.rows.len == 5
    check bar.sessionsOf("reliability").ids == @["s-asks-late", "s-retry"]
    check center.waitingIds == @["s-asks-early", "s-asks-late", "s-idle"]
    # One surface's reload asks once more, and every surface takes its answer.
    strip.load()
    check source.heldFleet.len == 2
    check list.state.val == asLoading               # the listing is out again
    check bar.state.val == asLoading and strip.state.val == asLoading
    # ... while each keeps showing what the earlier answer gave it.
    check list.rows.len == 5 and strip.tabs.ids == launchOrder
    check bar.sessionsOf("reliability").ids == @["s-asks-late", "s-retry"]
    check center.waitingIds == @["s-asks-early", "s-asks-late", "s-idle"]
    source.heldFleet.release(1)
    check source.heldFleet.pending == 0
    check list.state.val == asReady
    check list.rows.len == 5 and strip.tabs.len == 5
    # A frame the source sends is folded by each surface, through the one
    # subscription.
    let asks = session("s-late", "Pick a backoff", "throughput",
                       waits = "s-late:native-question:1", minutesAgo = 0)
    discard timeline.sendFrame(FleetFrame(kind: ffSession, session: asks))
    check "s-late" in strip.tabs.ids
    check "s-late" in list.rowIds
    check "s-late" in bar.sessionsOf("throughput").ids
    check "s-late" in center.waitingIds
    for vm in [ViewModel(strip), bar, list, center]: vm.dispose()
    check listing.readerCount == 0
    check timeline.frameSubscribers.activeCount == 1  # the host's listing lives on
    listing.dispose()
    check timeline.frameSubscribers.activeCount == 0

  test "each surface shows its own slice, its own loading and the listing's failure":
    let (source, timeline) = heldListing()
    let listing = newFleetListing(source)
    let strip = newSessionTabStripVM(listing, tabs = tsOpenedOnly)
    let list = newFleetSnapshotVM(listing)
    let bar = newInitiativeTabStripVM(listing)
    strip.load()
    list.load()
    # The bar has not loaded: it is idle while the others load.
    check strip.state.val == asLoading and list.state.val == asLoading
    check bar.state.val == asIdle
    source.heldFleet.release(0)
    # Each its own slice of the one answer: no tab until the operator opens
    # one, every session listed; the list's rows; the bar still empty.
    check strip.tabs.len == 0
    check strip.listedSessions.len == 5
    check list.rows.len == 5
    check bar.tabs.len == 0 and bar.state.val == asIdle
    check strip.openSession("s-idle")
    check strip.tabs.ids == @["s-idle"]
    check list.rows.len == 5                        # the strip's tab is its own
    # The bar loads with the answer still current: it is shown at once, and
    # the source is not asked again.
    bar.load()
    check source.heldFleet.len == 1
    check bar.state.val == asReady
    check bar.sessionsOf("reliability").ids == @["s-asks-late", "s-retry"]
    check bar.readiness.completeAt("initiative-tab-sessions") >= 0
    # After a frame the answer no longer describes the listing: a surface
    # that loads then asks again, and its answer reaches every surface.
    discard timeline.sendFrame(FleetFrame(kind: ffSession,
      session: session("s-new", "A new session", "", minutesAgo = 0)))
    check "s-new" in list.rowIds
    let late = newFleetSnapshotVM(listing)
    late.load()
    check source.heldFleet.len == 2
    check late.state.val == asLoading and late.rows.len == 0
    timeline.snapshot.sessions.add session("s-new", "A new session", "", minutesAgo = 0)
    source.heldFleet.release(1)
    check late.rowIds.len == 6 and "s-new" in late.rowIds
    check strip.tabs.ids == @["s-idle"]             # its opened tab kept
    # The listing fails: every loaded surface shows the failure.
    source.failing = {slFleet}
    list.load()
    source.heldFleet.release(2)
    check list.state.val == asError
    check list.error.val == "GET /api/v1/sessions failed"
    check strip.state.val == asError and late.state.val == asError
    check bar.state.val == asError
    check bar.error.val == "GET /api/v1/sessions failed"
    for vm in [ViewModel(strip), list, bar, late]: vm.dispose()
    listing.dispose()

  test "disposing one surface leaves the others live and keeps nothing of it":
    let (source, timeline) = heldListing()
    let listing = newFleetListing(source)
    let strip = newSessionTabStripVM(listing)
    let list = newFleetSnapshotVM(listing)
    let bar = newInitiativeTabStripVM(listing)
    strip.load()
    list.load()
    bar.load()
    source.heldFleet.release(0)
    check listing.readerCount == 3
    let progress = timeline.progressSubscribers.activeCount
    strip.dispose()
    check listing.readerCount == 2
    # Its own progress subscription went with it; the listing's frames stay.
    check timeline.progressSubscribers.activeCount == progress - 1
    check timeline.frameSubscribers.activeCount == 1
    let stripRevision = strip.revision.val
    let tabs = strip.tabs.ids
    let asks = session("s-later", "Pick a window", "reliability",
                       waits = "s-later:native-question:1", minutesAgo = 0)
    discard timeline.sendFrame(FleetFrame(kind: ffSession, session: asks))
    check "s-later" in list.rowIds
    check "s-later" in bar.sessionsOf("reliability").ids
    check strip.revision.val == stripRevision
    check strip.tabs.ids == tabs
    # A reload by another surface reaches the live ones only.
    list.load()
    source.heldFleet.release(1)
    check strip.revision.val == stripRevision
    check list.state.val == asReady and bar.state.val == asReady
    # A disposed surface's load asks nothing and joins nothing.
    strip.load()
    check source.heldFleet.len == 2
    check listing.readerCount == 2
    list.dispose()
    bar.dispose()
    check listing.readerCount == 0
    check timeline.progressSubscribers.activeCount == progress - 2
    listing.dispose()
    check timeline.frameSubscribers.activeCount == 0

  test "a source's reset starts every surface over and asks once":
    var asked: seq[int]
    let source = newHostFedDataSource(proc(loadId, pageSize: int) = asked.add loadId)
    let listing = newFleetListing(source)
    let strip = newSessionTabStripVM(listing)
    let list = newFleetSnapshotVM(listing)
    let center = centerOver(listing)
    strip.load()
    list.load()
    center.load()
    check asked.len == 1
    const sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
    let all = parseJson(sessionsJson)["items"]
    check source.deliver(HostMessage(kind: hmFleet, loadId: asked[0], ok: true,
      text: $(%*{"items": all, "total": all.len})))
    check strip.tabs.len >= 5 and list.rows.len >= 5 and center.waitingIds.len >= 5
    discard source.deliver(HostMessage(kind: hmFrame, stream: hsLifecycle,
      event: "resync", data: $(%*{"cursor": "e2-0", "reason": "no_cursor"})))
    check asked.len == 2
    check strip.tabs.len == 0 and center.waitingIds.len == 0
    check strip.readiness.completeAt("session-tabs") == -1
    check list.readiness.completeAt("fleet") == -1
    check center.readiness.completeAt("waiting") == -1
    check source.deliver(HostMessage(kind: hmFleet, loadId: asked[1], ok: true,
      text: $(%*{"items": all, "total": all.len})))
    check strip.tabs.len >= 5 and list.rows.len >= 5 and center.waitingIds.len >= 5
    check strip.readiness.completeAt("session-tabs") >= 0
    check list.readiness.completeAt("fleet") >= 0
    check center.readiness.completeAt("waiting") >= 0
    for vm in [ViewModel(strip), list, center]: vm.dispose()
    listing.dispose()

  test "a surface over a source owns its listing; one over a listing does not end it":
    let (source, timeline) = heldListing()
    # Alone: the strip makes its own listing and ends it with itself.
    let alone = newSessionTabStripVM(source)
    alone.load()
    check source.heldFleet.len == 1
    check alone.listing.readerCount == 1
    check timeline.frameSubscribers.activeCount == 1
    alone.dispose()
    check alone.listing.isDisposed
    check timeline.frameSubscribers.activeCount == 0
    # Given a listing: disposing the strip leaves the listing to its host.
    let listing = newFleetListing(source)
    let strip = newSessionTabStripVM(listing)
    check strip.listing == listing
    strip.load()
    check source.heldFleet.len == 2
    strip.dispose()
    check not listing.isDisposed
    check timeline.frameSubscribers.activeCount == 1
    listing.reload()
    check source.heldFleet.len == 3                 # still live, for the host
    # Ended by its host, it asks nothing more and delivers nothing.
    listing.dispose()
    check timeline.frameSubscribers.activeCount == 0
    let after = newFleetSnapshotVM(listing)
    after.load()
    check source.heldFleet.len == 3
    source.heldFleet.release(2)
    check after.rows.len == 0
    after.dispose()

  test "surfaces made under an owner leave the host's listing when the owner is disposed":
    # A host disposes its root, not each surface: every surface made in it
    # leaves the host's listing, a surface's own listing ends, and a listing
    # the host made in the same root ends with it.
    let (source, timeline) = heldListing()
    let listing = newFleetListing(source)        # outlives the root below
    var strip: SessionTabStripVM
    var list: FleetSnapshotVM
    var center: ControlCenterVM
    var alone: FleetSnapshotVM
    var inner: FleetListing
    createRoot proc(disposeRoot: proc()) =
      strip = newSessionTabStripVM(listing)
      list = newFleetSnapshotVM(listing)
      center = centerOver(listing)
      alone = newFleetSnapshotVM(source)        # a listing of its own
      inner = newFleetListing(source)           # the root's own listing
      let innerBar = newInitiativeTabStripVM(inner)
      strip.load()
      list.load()
      center.load()
      alone.load()
      innerBar.load()
      check source.heldFleet.len == 3
      check listing.readerCount == 3
      check inner.readerCount == 1
      check timeline.frameSubscribers.activeCount == 3
      for i in 0 ..< 3: source.heldFleet.release(i)
      check list.rows.len == 5 and alone.rows.len == 5
      check innerBar.sessionsOf("reliability").ids == @["s-asks-late", "s-retry"]
      disposeRoot()
    check strip.isDisposed and list.isDisposed and center.isDisposed
    check alone.isDisposed and alone.listing.isDisposed
    check inner.isDisposed and inner.readerCount == 0
    check listing.readerCount == 0                # nothing of the root kept
    check not listing.isDisposed
    check timeline.frameSubscribers.activeCount == 1   # the host's listing only
    discard timeline.sendFrame(FleetFrame(kind: ffSession,
      session: session("s-gone", "After the root", "", minutesAgo = 0)))
    check list.rows.len == 5                      # reached no disposed surface
    listing.dispose()
    check timeline.frameSubscribers.activeCount == 0

  test "one resume subscription reaches every surface that applies resumes":
    createRoot proc(disposeRoot: proc()) =
      let source = newPlaybackDataSource(playbackScenario("front-ends"), newTestClock(0))
      check source.seekMoment("port-asks")
      let listing = newFleetListing(source)
      let list = newFleetSnapshotVM(listing)
      let strip = newSessionTabStripVM(listing)
      let bar = newInitiativeTabStripVM(listing)
      let panel = newInitiativesVM(listing)
      # The fleet list, which applies no resumes, loads first: the listing
      # follows resumes from the first reader that does.
      list.load()
      check source.resumeSubscribers.activeCount == 0
      strip.load()
      bar.load()
      panel.load()
      check source.frameSubscribers.activeCount == 1
      check source.resumeSubscribers.activeCount == 1
      check strip.summaryText == "5 sessions" & Dot & "2 need input" & Dot & "3 running"
      let waiting = panel.rows[0].sessionCounts[saNeedsInput]
      check waiting > 0
      let barRevision = bar.revision.val
      let deliveries = source.resumeSubscribers.broadcast(
        success(ResumeEvent(sessionId: PortSessionId, atMs: PlaybackT0 + 61_000)))
      check deliveries == @[pdApplied]            # one subscription for all
      check strip.summaryText == "5 sessions" & Dot & "1 needs input" & Dot & "4 running"
      check panel.rows[0].sessionCounts[saNeedsInput] == waiting - 1
      check bar.revision.val > barRevision
      # The same resume again changes no surface.
      check source.resumeSubscribers.broadcast(
        success(ResumeEvent(sessionId: PortSessionId, atMs: PlaybackT0 + 62_000))) ==
        @[pdUnchanged]
      for vm in [ViewModel(list), strip, bar, panel]: vm.dispose()
      listing.dispose()
      check source.resumeSubscribers.activeCount == 0
      disposeRoot()

  test "every reader takes each answer and failure; one that leaves mid-delivery takes nothing more":
    # The listing's reader side, driven directly: readers that record what
    # they are handed, one of which takes the next one off the listing while
    # an answer is being handed out.
    let (source, timeline) = heldListing()
    let listing = newFleetListing(source)
    var log: seq[string]
    var second: ListingReader
    proc recorder(name: string; leaves = false): ListingReader =
      newListingReader(
        answered = proc(snapshot: FleetSnapshot) =
          log.add(name & " answer " & $snapshot.sessions.len)
          if leaves and second != nil: listing.leave(second),
        failed = proc(error: string) = log.add(name & " failed"),
        frame = proc(frame: FleetFrame): bool =
          log.add(name & " frame")
          true,
        resumed = nil,
        reset = proc() = log.add(name & " reset"),
        marks = nil, element = "")
    let first = recorder("a", leaves = true)
    second = recorder("b")
    listing.join(first)
    listing.join(second)                          # joins the load still out
    check source.heldFleet.len == 1
    source.heldFleet.release(0)
    check log == @["a answer 5"]                  # b left before its turn
    check listing.readerCount == 1
    listing.join(second)                          # a reader that left stays out
    check listing.readerCount == 1
    let third = recorder("c")
    listing.join(third)                           # the answer is current
    check source.heldFleet.len == 1
    check log == @["a answer 5", "c answer 5"]
    discard timeline.sendFrame(FleetFrame(kind: ffSession,
      session: session("s-new", "A new session", "", minutesAgo = 0)))
    check log[^2 .. ^1] == @["a frame", "c frame"]
    log = @[]
    source.failing = {slFleet}
    listing.reload()
    source.heldFleet.release(1)
    check log == @["a failed", "c failed"]
    let fourth = recorder("d")
    listing.join(fourth)                          # joins the failure
    check source.heldFleet.len == 2
    check log == @["a failed", "c failed", "d failed"]
    for reader in [first, third, fourth]: listing.leave(reader)
    check listing.readerCount == 0
    listing.dispose()

  when not defined(js):
    # Whether a disposed surface is freed is read from the native allocator
    # (`getOccupiedMem`), as the inbox's cursor case does; on JavaScript the
    # collector cannot be asked for a collection. The listing lives across
    # every round, as a host's does.
    test "surfaces made and disposed over one long-lived listing leave nothing on it":
      let (source, timeline) = heldListing()
      let listing = newFleetListing(source)
      let keeper = newFleetSnapshotVM(listing)
      keeper.load()
      source.heldFleet.release(0)
      proc grownBy(rounds: int; dispose: bool): int =
        var kept: seq[ViewModel]
        GC_fullCollect()
        let before = getOccupiedMem()
        for i in 0 ..< rounds:
          let strip = newSessionTabStripVM(listing)
          let bar = newInitiativeTabStripVM(listing)
          strip.load()                          # the answer is current:
          bar.load()                            # joined, nothing asked
          if dispose:
            strip.dispose()
            bar.dispose()
          else:
            kept.add strip
            kept.add bar
        GC_fullCollect()
        result = getOccupiedMem() - before
        for vm in kept: vm.dispose()
      const rounds = 300
      discard grownBy(30, dispose = true)       # the allocator's own warm-up
      # The control: surfaces kept live hold their readers and copies.
      let held = grownBy(rounds, dispose = false)
      check listing.readerCount == 1
      let after = grownBy(rounds, dispose = true)
      checkpoint "grown with live surfaces: " & $held & " bytes; disposed: " & $after
      check source.heldFleet.len == 1
      check listing.readerCount == 1
      check timeline.frameSubscribers.activeCount == 1
      check held > 0
      check after < held div 8
      keeper.dispose()
      listing.dispose()

suite "the gaze mark":
  test "off draws nothing; tracking and paused, with the key":
    let vm = newGazeStatusVM(gsOff, "Ctrl+Alt+G")
    check not vm.shown
    check vm.text == ""
    check vm.tooltip == ""
    vm.setState(gsTracking)
    check vm.shown and vm.text == "Gaze" and not vm.struck
    check vm.tooltip.endsWith("Ctrl+Alt+G pauses it.")
    check vm.togglePause()
    check vm.text == "Gaze paused" and vm.struck
    check vm.tooltip.endsWith("Ctrl+Alt+G resumes it.")
    check vm.togglePause()
    check vm.state.val == gsTracking
    vm.dispose()

  test "the pause key never turns tracking on":
    let vm = newGazeStatusVM(gsOff, "Ctrl+Alt+G")
    check not vm.togglePause()
    check vm.state.val == gsOff
    vm.dispose()

  test "the composer's chip follows the mark":
    let composer = newOmniboxComposerVM(router(), newScriptedActionSource("a"),
      [RouteTarget(kind: tkSession, id: "s", label: "S", available: true)])
    let vm = newGazeStatusVM(gsTracking, "Ctrl+Alt+G",
      onChange = proc(state: GazeState) = composer.setGaze(state))
    check vm.togglePause()
    check composer.gaze.val == gsPaused
    var labels: seq[string]
    for chip in composer.chips: labels.add chip.item.label
    check labels == @["Gaze paused"]
    check vm.togglePause()
    check composer.gaze.val == gsTracking
    vm.dispose()
    composer.dispose()
