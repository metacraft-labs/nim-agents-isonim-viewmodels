## The stand-in sources (`agent_harbor/stand_in_sources.nim`): what each
## parameter does to the answers, held calls answered in any order (and
## again, as a duplicate delivery), a stream with no events or with events
## sent right after the plans, raw callbacks kept past a cancellation, the
## command source's held discovery, a viewmodel over a stand-in whose
## answers come on fake time, and a stand-in in front of another source:
## its answers and streams, held calls released with that source's answer
## at the moment of release (or the load's failure then), what each held
## call asked, and no way to send an action.
##
## No mocks: the stand-ins are the package's own sources for stories and
## tests, exercised here through the seam's methods and through a real
## viewmodel. Every expectation is written out by hand; the data is
## invented. Time is read only through `FakeAsyncContext`; nothing sleeps.

import std/unittest
import isonim/core/owner
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels

const Now = 1_800_000_000_000'i64

proc plans(): seq[Initiative] =
  @[Initiative(id: "plan-a", title: "Plan A", repository: "example/a",
               progress: MilestoneFileProgress(
                 path: "a.milestones.org", title: "Plan A", currentMilestone: "A1",
                 milestones: @[MilestoneDetail(id: "A1", title: "First",
                                               status: "in_progress"),
                               MilestoneDetail(id: "A2", title: "Second",
                                               status: "planned")],
                 summary: MilestoneSummary(totalMilestones: 2, completedMilestones: 0,
                                           progressPercent: 0,
                                           currentMilestoneTitle: "First")))]

proc listing(ids: varargs[string]): FleetSnapshot =
  result = FleetSnapshot(capturedAtMs: Now)
  for id in ids:
    result.sessions.add FleetSession(id: id, planId: "plan-a", status: fsRunning,
                                     rawStatus: "running", createdAtMs: Now - 1000)

proc event(milestone, status: string): ProgressEvent =
  ProgressEvent(initiativeId: "plan-a", milestoneId: milestone, status: status)

type Answers = ref object
  fleet: seq[DataResult[FleetSnapshot]]
  plans: seq[DataResult[seq[Initiative]]]
  events: seq[DataResult[ProgressEvent]]

proc askFleet(source: AgentHarborDataSource; into: Answers) =
  source.loadFleet(proc(answer: DataResult[FleetSnapshot]) = into.fleet.add answer)

proc askPlans(source: AgentHarborDataSource; into: Answers) =
  source.loadInitiatives(proc(answer: DataResult[seq[Initiative]]) =
    into.plans.add answer)

proc follow(source: AgentHarborDataSource; into: Answers): ProgressSubscription =
  source.subscribeProgress(proc(answer: DataResult[ProgressEvent]): ProgressDelivery =
    into.events.add answer
    pdApplied)

suite "the stand-in data source":
  test "by default it answers every load at once, as the snapshot source does":
    let source = newStandInDataSource(standInSourceParams(plans(), listing("s1"),
                                                          label = "typical"))
    let got = Answers()
    source.askFleet(got)
    source.askPlans(got)
    check got.fleet.len == 1 and got.fleet[0].ok
    check got.fleet[0].value.sessions.len == 1
    check got.fleet[0].value.sessions[0].id == "s1"
    check got.plans.len == 1 and got.plans[0].ok
    check got.plans[0].value.len == 1 and got.plans[0].value[0].id == "plan-a"
    check source.heldFleet.len == 0 and source.heldInitiatives.len == 0
    # Its stream is open and sends what the host sends, and a later plans
    # load answers the plans after the event.
    let subscription = source.follow(got)
    check subscription.active
    check source.sendProgress(event("A1", "completed")) == @[pdApplied]
    check got.events.len == 1 and got.events[0].value.milestoneId == "A1"
    source.askPlans(got)
    check got.plans[1].value[0].progress.milestones[0].status == "completed"
    subscription.cancel()
    check source.progressSubscribers.activeCount == 0

  test "a held load waits for its answer; held calls answer in any order":
    let source = newStandInDataSource(standInSourceParams(plans(), listing("s1"),
      holding = {slFleet, slInitiatives}))
    let got = Answers()
    source.askFleet(got)
    source.askFleet(got)
    source.askPlans(got)
    check got.fleet.len == 0 and got.plans.len == 0
    check source.heldFleet.len == 2 and source.heldFleet.high == 1
    check source.heldFleet.pending == 2
    check source.heldInitiatives.len == 1
    # The second call first, then the first; each reaches its own caller.
    source.heldFleet.answer(1, listing("late"))
    check got.fleet.len == 1 and got.fleet[0].value.sessions[0].id == "late"
    check source.heldFleet.pending == 1
    source.heldFleet[0](failure[FleetSnapshot]("listing down"))
    check got.fleet.len == 2 and not got.fleet[1].ok
    check got.fleet[1].error == "listing down"
    check source.heldFleet.pending == 0
    source.heldInitiatives.fail(0, "plans down")
    check got.plans.len == 1 and got.plans[0].error == "plans down"
    # Answering a held call again delivers again (a source that breaks the
    # seam's answer-once contract); it was answered already, so nothing
    # more is pending.
    source.heldFleet.answer(1, listing("again"))
    check got.fleet.len == 3 and got.fleet[2].value.sessions[0].id == "again"
    check source.heldFleet.pending == 0

  test "holding one load answers the other at once; iteration covers the held calls":
    let source = newStandInDataSource(standInSourceParams(plans(),
      FleetSnapshot(capturedAtMs: Now), holding = {slInitiatives}))
    let got = Answers()
    source.askFleet(got)
    source.askPlans(got)
    source.askPlans(got)
    check got.fleet.len == 1 and got.fleet[0].value.capturedAtMs == Now
    check got.plans.len == 0
    for answer in source.heldInitiatives: answer(success(plans()))
    check got.plans.len == 2 and got.plans[0].ok and got.plans[1].ok
    check source.heldInitiatives.pending == 0

  test "a failing load answers at once with the failure; a held one is held":
    let source = newStandInDataSource(standInSourceParams(plans(),
      failing = {slFleet, slInitiatives}, failure = "server down"))
    let got = Answers()
    source.askFleet(got)
    source.askPlans(got)
    check got.fleet.len == 1 and got.fleet[0].error == "server down"
    check got.plans.len == 1 and got.plans[0].error == "server down"
    source.holding = {slFleet}
    source.askFleet(got)
    check got.fleet.len == 1 and source.heldFleet.len == 1

  test "a stand-in without a progress stream says so, as the seam's base does":
    let source = newStandInDataSource(standInSourceParams(plans(),
      label = "plans only", noProgressEvents = true))
    let got = Answers()
    let subscription = source.follow(got)
    check not subscription.active
    check got.events.len == 1 and not got.events[0].ok
    check got.events[0].error ==
      "the data source 'plans only' does not provide progress events"
    check source.progressSubscribers.activeCount == 0

  test "kept raw callbacks reach a subscriber its cancelled handle refuses":
    let source = newStandInDataSource(standInSourceParams(plans(),
      keepsProgressCallbacks = true))
    let got = Answers()
    let subscription = source.follow(got)
    check source.rawProgressCallbacks.len == 1
    subscription.cancel()
    check source.sendProgress(event("A1", "completed")).len == 0
    check got.events.len == 0
    check source.rawProgressCallbacks[0](success(event("A2", "completed"))) == pdApplied
    check got.events.len == 1 and got.events[0].value.milestoneId == "A2"
    # Off by default: nothing is kept.
    let plain = newStandInDataSource(standInSourceParams(plans()))
    discard plain.follow(got)
    check plain.rawProgressCallbacks.len == 0

  test "queued events are sent once, right after a plans load is answered":
    let source = newStandInDataSource(standInSourceParams(plans(),
      sendAfterPlans = @[event("A1", "completed")]))
    let got = Answers()
    discard source.follow(got)
    source.askPlans(got)
    check got.plans.len == 1
    check got.events.len == 1 and got.events[0].value.milestoneId == "A1"
    check source.sendAfterPlans.len == 0
    source.askPlans(got)
    check got.events.len == 1
    # Refilled, and with the plans held: sent when the held call is
    # answered, after the answer; a failed answer sends nothing.
    source.holding = {slInitiatives}
    source.sendAfterPlans = @[event("A2", "in_progress")]
    source.askPlans(got)
    source.askPlans(got)
    source.heldInitiatives.fail(0, "plans down")
    check got.events.len == 1 and source.sendAfterPlans.len == 1
    source.heldInitiatives.answer(1, plans())
    check got.plans.len == 4
    check got.events.len == 2 and got.events[1].value.milestoneId == "A2"
    check source.sendAfterPlans.len == 0

  test "each stand-in is fresh: two made from one set of parameters share nothing":
    let params = standInSourceParams(plans(), holding = {slInitiatives})
    let first = newStandInDataSource(params)
    let second = newStandInDataSource(params)
    let got = Answers()
    first.askPlans(got)
    check first.heldInitiatives.len == 1 and second.heldInitiatives.len == 0
    discard first.sendProgress(event("A1", "completed"))
    check second.initiatives[0].progress.milestones[0].status == "in_progress"

  test "a viewmodel over held loads marks its readiness when the answers come, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let source = newStandInDataSource(standInSourceParams(plans(),
        holding = {slFleet, slInitiatives}))
      let list = newInitiativesVM(source)
      list.load()
      check list.state.val == asLoading
      check source.heldFleet.len == 1 and source.heldInitiatives.len == 1
      clock.advance(70)
      source.heldInitiatives.answer(0, plans())
      check list.state.val == asReady
      check list.rows.len == 1 and list.rows[0].id == "plan-a"
      check list.readiness.completeAt("initiatives") == 70
      check not list.readiness.has("initiative-sessions")
      clock.advance(30)
      source.heldFleet.answer(0, listing("s1"))
      check list.readiness.completeAt("initiative-sessions") == 100
      check list.rows[0].sessions.len == 1 and list.rows[0].sessions[0].id == "s1"
      # Disposed with a reload out: its answers, when they come, move nothing.
      list.load()
      let before = list.revision.val
      list.dispose()
      source.heldInitiatives.answer(1, @[])
      source.heldFleet.answer(1, listing())
      check list.revision.val == before
      check list.rows.len == 1
      disposeRoot()

suite "the stand-in in front of another source":
  proc scriptedInbox(): ScriptedActionSource =
    ScriptedActionSource(inboxFixture("populated"))

  proc next(): CursorPost = CursorPost(direction: pdNext, expectedVersion: -1)

  test "what it does not hold is the other source's: its answers, streams and writes":
    let scripted = scriptedInbox()
    let source = newStandInDataSource(standInSourceParams(label = "in front",
                                                          over = scripted))
    var read: DataResult[InboxRead]
    source.loadInboxRead("default", proc(answer: DataResult[InboxRead]) = read = answer)
    check read.ok
    check read.value.snapshot.items.len == scripted.inbox.items.len
    check read.value.snapshot.items.len > 0
    # The notice stream is the scripted source's: a post through the
    # stand-in moves the scripted cursor and its notice reaches the
    # subscriber.
    var notices = 0
    let subscription = source.subscribeInboxNotices(
      proc(answer: DataResult[InboxNotice]): ProgressDelivery =
        inc notices
        pdApplied)
    check subscription.active
    var moved: DataResult[CursorAnswer]
    source.postInboxCursor("default", next(),
                           proc(answer: DataResult[CursorAnswer]) = moved = answer)
    check moved.ok and moved.value.hasItem
    check notices == 1
    check scripted.cursorOf("default").current.id == moved.value.item.id
    # A write goes to the scripted source, which records it.
    var receipt: DataResult[ActionReceipt]
    source.submitAction(OperatorAction(kind: oaMarkViewing, itemId: "item-1"),
                        proc(answer: DataResult[ActionReceipt]) = receipt = answer)
    check receipt.ok
    check scripted.record.len == 1
    # The reset stream is the scripted source's too, and only that one: a
    # reset it sends reaches the stand-in's reset subscriber and not a
    # session's reset subscriber, which no scripted reset concerns.
    var resets, sessionResets = 0
    let resetSub = source.subscribeResets(
      proc(answer: DataResult[StreamReset]): ProgressDelivery =
        if answer.ok: inc resets
        pdApplied)
    let sessionResetSub = source.subscribeSessionResets("s1",
      proc(answer: DataResult[StreamReset]): ProgressDelivery =
        inc sessionResets
        pdApplied)
    check resetSub.active
    discard scripted.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
    check resets == 1
    check sessionResets == 0
    resetSub.cancel()
    sessionResetSub.cancel()
    subscription.cancel()

  test "held posts keep what they asked; released in order with the source's answer then":
    let scripted = scriptedInbox()
    let source = newStandInDataSource(standInSourceParams(over = scripted,
                                                          holding = {slCursorPost}))
    var answers: seq[string]
    for i in 0 .. 2:
      var post = next()
      post.landedOn = "landed-" & $i
      source.postInboxCursor("default", post,
        proc(answer: DataResult[CursorAnswer]) = answers.add answer.value.item.id)
    check answers.len == 0
    check source.heldCursorPosts.len == 3 and source.heldCursorPosts.pending == 3
    check source.heldCursorPosts.request(1).load == slCursorPost
    check source.heldCursorPosts.request(1).cursorName == "default"
    check source.heldCursorPosts.request(1).post.landedOn == "landed-1"
    check source.heldCursorPosts.request(2).post.direction == pdNext
    # Nothing moved the scripted cursor yet: a held post is not sent.
    check scripted.cursorOf("default").visited.len == 0
    source.heldCursorPosts.releaseNext()
    check answers.len == 1 and source.heldCursorPosts.pending == 2
    let first = answers[0]
    check scripted.cursorOf("default").current.id == first
    source.heldCursorPosts.releasePending()
    check answers.len == 3 and source.heldCursorPosts.pending == 0
    check answers[1] != first   # each answered by the cursor as it stood then
    source.heldCursorPosts.releasePending()   # nothing left: nothing again
    check answers.len == 3

  test "a released call answers as the source is now, or with the load's failure then":
    let scripted = scriptedInbox()
    let source = newStandInDataSource(standInSourceParams(over = scripted,
      holding = {slItemDetail}, failure = "the page cannot be read"))
    let item = InboxItemRef(id: scripted.details[0].itemId)
    var pages: seq[DataResult[InboxItemDetail]]
    for _ in 0 .. 1:
      source.loadInboxItemDetail(item, proc(answer: DataResult[InboxItemDetail]) =
        pages.add answer)
    check source.heldItemDetails.request(0).item == item
    scripted.details[0].prompt = "changed since the call"
    source.heldItemDetails.release(0)
    check pages.len == 1 and pages[0].ok
    check pages[0].value.prompt == "changed since the call"
    source.failing.incl slItemDetail
    source.heldItemDetails.release(1)
    check pages.len == 2 and not pages[1].ok
    check pages[1].error == "the page cannot be read"
    # Released again: a duplicate delivery, as `answer` passes on.
    source.failing.excl slItemDetail
    source.heldItemDetails.release(1)
    check pages.len == 3 and pages[2].ok

  test "with no way to send an action it answers the seam's base, in its own label":
    let scripted = scriptedInbox()
    let source = newStandInDataSource(standInSourceParams(label = "reads only",
      over = scripted, noActions = true))
    var receipt: DataResult[ActionReceipt]
    source.submitAction(OperatorAction(kind: oaMarkViewing, itemId: "item-1"),
                        proc(answer: DataResult[ActionReceipt]) = receipt = answer)
    check not receipt.ok
    check receipt.error == "the data source 'reads only' does not provide operator actions"
    check scripted.record.len == 0

  test "without another source a held history is released with its own answer":
    let source = newStandInDataSource(standInSourceParams(label = "own data",
                                                          holding = {slSessionEvents}))
    var history: seq[DataResult[SessionEventHistory]]
    source.loadSessionEvents("s9", proc(answer: DataResult[SessionEventHistory]) =
      history.add answer)
    check history.len == 0
    check source.heldSessionEvents.request(0).sessionId == "s9"
    source.heldSessionEvents.release(0)
    check history.len == 1 and not history[0].ok and history[0].missing
    check history[0].error == "no session s9 in own data"

  test "a call held with `hold` alone has no source to release it":
    var held: HeldCalls[int]
    held.hold(proc(answer: DataResult[int]) = discard)
    expect ValueError:
      held.release(0)
    check held.pending == 1

suite "the stand-in command source":
  const Body = """{"commands": [
    {"id": "search", "aliases": ["s"], "title": "Search sessions",
     "kind": "results", "source": "builtin"},
    {"id": "runbooks", "aliases": ["rb"], "title": "Search runbooks",
     "kind": "results", "source": "extension:runbook-index",
     "surfaces": ["omnibox"]}
  ]}"""

  proc commands(): seq[InputCommand] =
    let d = parseDiscovery(Body, [("runbook-index", "Runbook index")])
    doAssert d.ok
    d.commands

  proc ids(answer: DataResult[seq[InputCommand]]): seq[string] =
    for c in answer.value: result.add c.id

  test "without holding it answers at once, as the scripted source does":
    let source = newStandInCommandSource(commands())
    var got: seq[DataResult[seq[InputCommand]]]
    source.discover("omnibox", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    source.discover("sidebar", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    check got.len == 2
    check got[0].ids == @["search", "runbooks"]
    check got[1].ids == @["search"]
    check source.heldDiscoveries.len == 0

  test "held discoveries answer with what is listed then, on the surface asked":
    let source = newStandInCommandSource(commands(), holdsDiscovery = true)
    var got: seq[DataResult[seq[InputCommand]]]
    source.discover("omnibox", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    source.discover("sidebar", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    source.discover("omnibox", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    check got.len == 0 and source.heldDiscoveries.len == 3
    source.answerDiscovery(1)
    check got.len == 1 and got[0].ids == @["search"]
    source.answerDiscovery(2)
    check got.len == 2 and got[1].ids == @["search", "runbooks"]
    source.disableExtension("runbook-index")
    source.answerDiscovery(0)
    check got.len == 3 and got[2].ids == @["search"]
    check source.heldDiscoveries.pending == 0
    source.failDiscovery(2, "connection refused")   # again: delivered again
    check got.len == 4 and not got[3].ok and got[3].error == "connection refused"
    # Unreachable at the answer: the held call fails with the reason.
    source.unreachable = "Agent Harbor is not reachable"
    source.discover("omnibox", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    source.answerDiscovery(3)
    check got.len == 5 and got[4].error == "Agent Harbor is not reachable"
    # `[^1]` is the last call held: here answered as a surface it lacks.
    source.discover("omnibox", proc(a: DataResult[seq[InputCommand]]) = got.add a)
    source.heldDiscoveries[^1](missingResult[seq[InputCommand]]("no such surface"))
    check got.len == 6 and got[5].missing and got[5].error == "no such surface"

suite "the stand-in's session connection":
  test "a story sets a session's state; it is the query's answer, and a change is delivered once":
    let source = newStandInDataSource(standInSourceParams())
    var seen: seq[SessionConnection]
    let before = source.sessionConnection("s1")
    let subscription = source.subscribeSessionConnection("s1", proc(
        answer: DataResult[SessionConnection]): ProgressDelivery =
      if answer.ok: seen.add answer.value
      pdApplied)
    let first = source.setSessionConnection("s1", scConnecting)
    let again = source.setSessionConnection("s1", scConnecting)
    let other = source.setSessionConnection("s2", scError)
    let second = source.setSessionConnection("s1", scConnected)
    subscription.cancel()
    let cancelled = source.setSessionConnection("s1", scReconnecting)
    check before == scNone
    check first == @[pdApplied]
    check again.len == 0
    check other.len == 0
    check second == @[pdApplied]
    check cancelled.len == 0
    check seen == @[scConnecting, scConnected]
    check source.sessionConnection("s1") == scReconnecting
    check source.sessionConnection("s2") == scError
