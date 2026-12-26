## Stand-in sources for the Agent Harbor viewmodels' seams, with answers a
## story or a test holds and gives when it chooses.
##
## A viewmodel here reads through injected seams: the data-source seam
## (`data_source.nim`, every load answered through a callback exactly once,
## possibly inside the call, possibly later, possibly never) and the
## omnibox's input-command seam (`result_sources.nim`). The fixture,
## snapshot, pending and failing sources show a load that answers at once,
## one that never answers and one that fails. None of them shows the
## orders in between: an answer that comes after a newer load was asked,
## after the viewmodel was disposed, inside a batch, or a stream event sent
## right after an answer. Those orders are what a slow or busy server
## produces, and they are where a viewmodel's stale-answer and disposal
## rules live, so stories and tests need a source that stages them on
## demand.
##
## This module is that source, one per seam, parametric in the data it
## serves and the behaviour it prescribes, so a story, a test or a
## consumer's test tunes it with parameters instead of writing a source of
## its own:
##
## - `StandInDataSource` (`newStandInDataSource` over `StandInSourceParams`,
##   built by `standInSourceParams`): a snapshot source (the given listing,
##   plans and session histories; a progress stream that sends what the host
##   sends through `sendProgress`) that can also hold the listing's and the
##   plans' loads (`holding`, answered through `heldFleet` and
##   `heldInitiatives`), fail them (`failing`), have no progress stream at
##   all (`noProgressEvents`), keep every progress callback it was
##   given raw so a delivery past a cancellation can be staged
##   (`keepsProgressCallbacks`, `rawProgressCallbacks`), and send queued
##   progress events right after it answers the plans (`sendAfterPlans`).
##   As a snapshot source, it reports each session's connection state a
##   story or a test sets (`setSessionConnection`), and delivers each change
##   to that session's subscribers. Given another source (`over`), it
##   stands in front of it instead: every load and stream it does not hold,
##   fail or withhold is that source's, so the inbox, a change and the test
##   runs can be held over the prototypes' scripted sources. It holds and
##   fails every load a viewmodel waits on (`StandInLoad`), releases a held
##   call with the answer its source gives at that moment (`release`), and
##   can have no way to send an action (`noActions`) or to read a file
##   whole (`noFileContents`).
## - `StandInCommandSource` (`newStandInCommandSource`): the scripted
##   command source with its discovery answers held (`holdsDiscovery`,
##   `heldDiscoveries`) until `answerDiscovery` answers one with the
##   commands listed at that moment, or `failDiscovery` fails it.
##
## Why a stand-in and not the production sources: the live sources answer
## when a server does, so the order of answers cannot be chosen, and the
## prototypes' sources answer at once or never. A held call is the only way
## to have a load still out when the viewmodel asks again or is disposed.
## Everything else a stand-in does is what the snapshot and scripted sources
## do, so its answers have the shapes a real source's have.
##
## A stand-in never sleeps and implements no delay of its own: holding an
## answer is a step a story or a test takes, not a latency, and it never
## reaches a server. A held call never answers on its own.

import std/json
import nim_agents/agent_harbor/test_runs as domain_test_runs
import ./data_source
import ./result_sources

export data_source, result_sources

# ---------------------------------------------------------------------------
# Held calls
# ---------------------------------------------------------------------------

type
  StandInLoad* = enum
    ## The loads whose behaviour a stand-in's parameters choose.
    slFleet = "fleet"                ## `loadFleet`, the session listing
    slInitiatives = "initiatives"    ## `loadInitiatives`, the plans
    slSessionEvents = "session events"  ## `loadSessionEvents`, one history
    slLinkSpans = "link spans"       ## `loadLinkSpans`
    slSessionTestRuns = "session test runs"  ## `loadSessionTestRuns`
    slTestPlatforms = "test platforms"  ## `loadTestPlatforms`
    slTestCatalog = "test catalog"   ## `loadTestCatalog`
    slReviewRecord = "review record" ## `loadReviewRecord`
    slChangeDiff = "change diff"     ## `loadChangeDiff`
    slFileDiff = "file diff"         ## `loadFileDiff`
    slFileContent = "file content"   ## `loadFileContent`
    slInboxRead = "inbox read"       ## `loadInboxRead`
    slCursorPost = "cursor post"     ## `postInboxCursor`
    slItemDetail = "item detail"     ## `loadInboxItemDetail`

  StandInRequest* = object
    ## What one call asked, in the fields its load takes (the others stay
    ## empty).
    load*: StandInLoad
    sessionId*: string               ## a session's loads and a change's diffs
    base*: string                    ## `loadChangeDiff`, `loadFileDiff`
    path*: string                    ## `loadFileDiff`, `loadFileContent`
    snapshotId*: string              ## `loadFileContent`
    cursorName*: string              ## `loadInboxRead`, `postInboxCursor`
    post*: CursorPost                ## `postInboxCursor`
    item*: InboxItemRef              ## `loadInboxItemDetail`
    scope*: ReviewScope              ## `loadReviewRecord`
    change*: string                  ## `loadTestCatalog`
    platform*: seq[string]           ## `loadTestCatalog`

  HeldCall[T] = ref object
    done: proc(answer: DataResult[T]) {.closure.}
    ask: proc(done: proc(answer: DataResult[T]) {.closure.}) {.closure.}
      ## What the stand-in answers the call with now; nil for a call held
      ## with `hold` alone.
    request: StandInRequest
    answered: bool

  HeldCalls*[T] = object
    ## The calls of one kind of load a stand-in holds, in call order, each
    ## answered by `answer`, `fail`, `release` or the callback `h[i]`
    ## gives. The seam answers a call once; answering a held call again
    ## stages a source that breaks that (a duplicate delivery), which a
    ## viewmodel has to tolerate, so it is passed on, not refused.
    calls: seq[HeldCall[T]]

proc hold*[T](held: var HeldCalls[T]; done: proc(answer: DataResult[T]) {.closure.}) =
  ## Keeps `done` as the next call, unanswered.
  held.calls.add HeldCall[T](done: done)

proc hold*[T](held: var HeldCalls[T]; done: proc(answer: DataResult[T]) {.closure.};
              ask: proc(done: proc(answer: DataResult[T]) {.closure.}) {.closure.};
              request: StandInRequest) =
  ## Keeps `done` as the next call, unanswered, with what it asked and how
  ## to answer it now (`release`).
  held.calls.add HeldCall[T](done: done, ask: ask, request: request)

proc settle[T](call: HeldCall[T]; answer: DataResult[T]) =
  call.answered = true
  call.done(answer)

proc len*[T](held: HeldCalls[T]): int =
  ## How many calls were held, answered or not.
  held.calls.len

proc high*[T](held: HeldCalls[T]): int =
  ## The index of the last call held (-1 when none was).
  held.calls.len - 1

proc pending*[T](held: HeldCalls[T]): int =
  ## How many held calls have not been answered at all.
  for call in held.calls:
    if not call.answered: inc result

proc `[]`*[T](held: HeldCalls[T]; at: int): proc(answer: DataResult[T]) {.closure.} =
  ## A callback that answers call `at`, as the seam's own callback would.
  let call = held.calls[at]
  result = proc(answer: DataResult[T]) = call.settle(answer)

proc `[]`*[T](held: HeldCalls[T]; at: BackwardsIndex): proc(answer: DataResult[T]) {.closure.} =
  ## `held[^1]` is the last call held, and so on.
  held[held.calls.len - int(at)]

iterator items*[T](held: HeldCalls[T]): proc(answer: DataResult[T]) {.closure.} =
  ## The callbacks of the calls held so far, in call order (see `[]`).
  for at in 0 ..< held.calls.len:
    yield held[at]

proc answer*[T](held: HeldCalls[T]; at: int; value: T) =
  ## Answers call `at` with `value`.
  held.calls[at].settle(success(value))

proc fail*[T](held: HeldCalls[T]; at: int; reason: string) =
  ## Fails call `at` with `reason`.
  held.calls[at].settle(failure[T](reason))

proc request*[T](held: HeldCalls[T]; at: int): StandInRequest =
  ## What call `at` asked.
  held.calls[at].request

proc release*[T](held: HeldCalls[T]; at: int) =
  ## Answers call `at` as the stand-in would answer that call now: the
  ## load's failure if it is failing now, otherwise the answer its source
  ## gives at this moment (so a source changed since the call answers as
  ## changed). Raises `ValueError` for a call held with `hold` alone, which
  ## has no source to ask.
  let call = held.calls[at]
  if call.ask.isNil:
    raise newException(ValueError, "held call " & $at & " has no source to answer it")
  call.ask(proc(answer: DataResult[T]) = call.settle(answer))

proc releaseNext*[T](held: HeldCalls[T]) =
  ## Releases the oldest call not answered yet (none: does nothing).
  for at in 0 ..< held.calls.len:
    if not held.calls[at].answered:
      held.release(at)
      return

proc releasePending*[T](held: HeldCalls[T]) =
  ## Releases every call not answered yet, in call order, as a server
  ## answers the requests it was sent. A call made while releasing is not
  ## released by this one.
  let upTo = held.calls.len
  for at in 0 ..< upTo:
    if not held.calls[at].answered: held.release(at)

# ---------------------------------------------------------------------------
# The data-source stand-in
# ---------------------------------------------------------------------------

type
  StandInSourceParams* = object
    ## Everything that tells one stand-in from another.
    label*: string
    snapshot*: FleetSnapshot         ## What the listing answers.
    initiatives*: seq[Initiative]    ## What the plans answer.
    sessionEvents*: seq[(string, seq[JsonNode])]
      ## Each session's events, oldest first (`loadSessionEvents`).
    over*: AgentHarborDataSource
      ## nil: the stand-in answers from the data above. Otherwise every
      ## load and stream it does not hold, fail or withhold is this
      ## source's.
    holding*: set[StandInLoad]
      ## Loads whose calls are held until answered; a held load is held,
      ## failing or not.
    failing*: set[StandInLoad]       ## Loads that answer at once with `failure`.
    failure*: string
    noProgressEvents*: bool
      ## True: no progress stream (the seam's base answer, "does not
      ## provide progress events").
    noActions*: bool
      ## True: no way to send an action (the seam's base answer, "does not
      ## provide operator actions").
    noFileContents*: bool
      ## True: no way to read a file whole (the seam's base answer, "does
      ## not provide file contents").
    keepsProgressCallbacks*: bool
      ## Also keep every progress callback raw (`rawProgressCallbacks`).
    sendAfterPlans*: seq[ProgressEvent]
      ## Sent once each, right after a plans load is answered successfully.

  StandInDataSource* = ref object of SnapshotDataSource
    ## A snapshot source, or a source in front of another, whose answers
    ## its parameters shape (see the module comment).
    over*: AgentHarborDataSource
    holding*: set[StandInLoad]
    failing*: set[StandInLoad]
    failure*: string
    noProgressEvents*: bool
    noActions*: bool
    noFileContents*: bool
    keepsProgressCallbacks*: bool
    sendAfterPlans*: seq[ProgressEvent]
      ## Still to send; emptied when sent, and may be refilled.
    heldFleet*: HeldCalls[FleetSnapshot]
    heldInitiatives*: HeldCalls[seq[Initiative]]
    heldSessionEvents*: HeldCalls[SessionEventHistory]
    heldLinkSpans*: HeldCalls[seq[MessageLinkSpans]]
    heldSessionTestRuns*: HeldCalls[seq[domain_test_runs.TestRunState]]
    heldTestPlatforms*: HeldCalls[seq[domain_test_runs.PlatformOffer]]
    heldTestCatalogs*: HeldCalls[domain_test_runs.PlatformCatalog]
    heldReviewRecords*: HeldCalls[TaskReview]
    heldChangeDiffs*: HeldCalls[SessionDiff]
    heldFileDiffs*: HeldCalls[ChangedFile]
    heldFileContents*: HeldCalls[string]
    heldInboxReads*: HeldCalls[InboxRead]
    heldCursorPosts*: HeldCalls[CursorAnswer]
    heldItemDetails*: HeldCalls[InboxItemDetail]
    rawProgressCallbacks*: seq[ProgressCallback]
      ## Every progress callback given, when `keepsProgressCallbacks`.

proc standInSourceParams*(initiatives: seq[Initiative] = @[];
                          snapshot = FleetSnapshot();
                          label = "stand-in source";
                          sessionEvents: seq[(string, seq[JsonNode])] = @[];
                          holding: set[StandInLoad] = {};
                          failing: set[StandInLoad] = {};
                          failure = "the stand-in source failed";
                          noProgressEvents = false;
                          keepsProgressCallbacks = false;
                          sendAfterPlans: seq[ProgressEvent] = @[];
                          over: AgentHarborDataSource = nil;
                          noActions = false;
                          noFileContents = false): StandInSourceParams =
  ## The parameters; the defaults answer every load at once and keep an
  ## open, quiet progress stream, as the snapshot source does.
  StandInSourceParams(label: label, snapshot: snapshot, initiatives: initiatives,
    sessionEvents: sessionEvents, over: over, holding: holding, failing: failing,
    failure: failure, noProgressEvents: noProgressEvents, noActions: noActions,
    noFileContents: noFileContents,
    keepsProgressCallbacks: keepsProgressCallbacks, sendAfterPlans: sendAfterPlans)

proc newStandInDataSource*(params: StandInSourceParams): StandInDataSource =
  ## The stand-in for `params`. Each call makes a fresh source: two stories
  ## never share data or held calls.
  StandInDataSource(label: params.label, snapshot: params.snapshot,
    initiatives: params.initiatives, sessionEvents: params.sessionEvents,
    over: params.over, holding: params.holding, failing: params.failing,
    failure: params.failure, noProgressEvents: params.noProgressEvents,
    noActions: params.noActions, noFileContents: params.noFileContents,
    keepsProgressCallbacks: params.keepsProgressCallbacks,
    sendAfterPlans: params.sendAfterPlans)

proc serve[T](source: StandInDataSource; load: StandInLoad; held: var HeldCalls[T];
              request: StandInRequest; done: proc(answer: DataResult[T]) {.closure.};
              ask: proc(done: proc(answer: DataResult[T]) {.closure.}) {.closure.}) =
  ## One load: held, failed, or answered at once by `ask` (the stand-in's
  ## own data or its `over` source). A held call is released later with
  ## what this would answer then.
  let answerNow = proc(d: proc(answer: DataResult[T]) {.closure.}) =
    if load in source.failing: d(failure[T](source.failure))
    else: ask(d)
  var asked = request
  asked.load = load
  if load in source.holding: held.hold(done, answerNow, asked)
  else: answerNow(done)

method loadFleet*(source: StandInDataSource; done: FleetCallback) =
  ## The listing: held, failed, or answered at once (`snapshot`, or the
  ## `over` source's).
  source.serve(slFleet, source.heldFleet, StandInRequest(), done,
    proc(d: FleetCallback) =
      if source.over.isNil: d(success(source.snapshot))
      else: source.over.loadFleet(d))

proc sendQueued(source: StandInDataSource) =
  let queued = source.sendAfterPlans
  source.sendAfterPlans = @[]
  for event in queued:
    discard source.sendProgress(event)

method loadInitiatives*(source: StandInDataSource; done: InitiativesCallback) =
  ## The plans: held, failed, or answered at once (`initiatives`, or the
  ## `over` source's). A successful answer, held or not, is followed at
  ## once by the queued `sendAfterPlans` events.
  let answerThenSend = proc(answer: DataResult[seq[Initiative]]) =
    done(answer)
    if answer.ok: source.sendQueued()
  source.serve(slInitiatives, source.heldInitiatives, StandInRequest(), answerThenSend,
    proc(d: InitiativesCallback) =
      if source.over.isNil: d(success(source.initiatives))
      else: source.over.loadInitiatives(d))

method loadSessionEvents*(source: StandInDataSource; sessionId: string;
                          done: EventsCallback) =
  ## One session's history: held, failed, or answered at once.
  source.serve(slSessionEvents, source.heldSessionEvents,
    StandInRequest(sessionId: sessionId), done,
    proc(d: EventsCallback) =
      if source.over.isNil: procCall loadSessionEvents(SnapshotDataSource(source), sessionId, d)
      else: source.over.loadSessionEvents(sessionId, d))

method loadLinkSpans*(source: StandInDataSource; sessionId: string;
                      done: LinkSpansCallback) =
  ## A session's link spans: held, failed, or answered at once.
  source.serve(slLinkSpans, source.heldLinkSpans,
    StandInRequest(sessionId: sessionId), done,
    proc(d: LinkSpansCallback) =
      if source.over.isNil: procCall loadLinkSpans(SnapshotDataSource(source), sessionId, d)
      else: source.over.loadLinkSpans(sessionId, d))

method loadSessionTestRuns*(source: StandInDataSource; sessionId: string;
                            done: SessionTestRunsCallback) =
  ## A session's test runs: held, failed, or answered at once.
  source.serve(slSessionTestRuns, source.heldSessionTestRuns,
    StandInRequest(sessionId: sessionId), done,
    proc(d: SessionTestRunsCallback) =
      if source.over.isNil:
        procCall loadSessionTestRuns(SnapshotDataSource(source), sessionId, d)
      else: source.over.loadSessionTestRuns(sessionId, d))

method loadTestPlatforms*(source: StandInDataSource; done: TestPlatformsCallback) =
  ## The test platforms: held, failed, or answered at once.
  source.serve(slTestPlatforms, source.heldTestPlatforms, StandInRequest(), done,
    proc(d: TestPlatformsCallback) =
      if source.over.isNil: procCall loadTestPlatforms(SnapshotDataSource(source), d)
      else: source.over.loadTestPlatforms(d))

method loadTestCatalog*(source: StandInDataSource; change: string;
                        platform: seq[string]; done: TestCatalogCallback) =
  ## A platform's test catalog: held, failed, or answered at once.
  source.serve(slTestCatalog, source.heldTestCatalogs,
    StandInRequest(change: change, platform: platform), done,
    proc(d: TestCatalogCallback) =
      if source.over.isNil:
        procCall loadTestCatalog(SnapshotDataSource(source), change, platform, d)
      else: source.over.loadTestCatalog(change, platform, d))

method loadReviewRecord*(source: StandInDataSource; scope: ReviewScope;
                         done: ReviewCallback) =
  ## A change's review record: held, failed, or answered at once.
  source.serve(slReviewRecord, source.heldReviewRecords,
    StandInRequest(scope: scope), done,
    proc(d: ReviewCallback) =
      if source.over.isNil: procCall loadReviewRecord(SnapshotDataSource(source), scope, d)
      else: source.over.loadReviewRecord(scope, d))

method loadChangeDiff*(source: StandInDataSource; sessionId, base: string;
                       done: SessionDiffCallback) =
  ## A change's diff against `base`: held, failed, or answered at once.
  source.serve(slChangeDiff, source.heldChangeDiffs,
    StandInRequest(sessionId: sessionId, base: base), done,
    proc(d: SessionDiffCallback) =
      if source.over.isNil:
        procCall loadChangeDiff(SnapshotDataSource(source), sessionId, base, d)
      else: source.over.loadChangeDiff(sessionId, base, d))

method loadFileDiff*(source: StandInDataSource; sessionId, base, path: string;
                     done: FileDiffCallback) =
  ## One file's diff: held, failed, or answered at once.
  source.serve(slFileDiff, source.heldFileDiffs,
    StandInRequest(sessionId: sessionId, base: base, path: path), done,
    proc(d: FileDiffCallback) =
      if source.over.isNil:
        procCall loadFileDiff(SnapshotDataSource(source), sessionId, base, path, d)
      else: source.over.loadFileDiff(sessionId, base, path, d))

method loadFileContent*(source: StandInDataSource; sessionId, path,
                        snapshotId: string; done: FileContentCallback) =
  ## One file read whole at a snapshot: held, failed, or answered at once;
  ## the seam's "does not provide" answer (in this stand-in's label) when
  ## `noFileContents`.
  if source.noFileContents:
    procCall loadFileContent(AgentHarborDataSource(source), sessionId, path,
                             snapshotId, done)
    return
  source.serve(slFileContent, source.heldFileContents,
    StandInRequest(sessionId: sessionId, path: path, snapshotId: snapshotId), done,
    proc(d: FileContentCallback) =
      if source.over.isNil:
        procCall loadFileContent(SnapshotDataSource(source), sessionId, path,
                                 snapshotId, d)
      else: source.over.loadFileContent(sessionId, path, snapshotId, d))

method loadInboxRead*(source: StandInDataSource; cursorName: string;
                      done: InboxReadCallback) =
  ## A read of the inbox through cursor `cursorName`: held, failed, or
  ## answered at once.
  source.serve(slInboxRead, source.heldInboxReads,
    StandInRequest(cursorName: cursorName), done,
    proc(d: InboxReadCallback) =
      if source.over.isNil: procCall loadInboxRead(SnapshotDataSource(source), cursorName, d)
      else: source.over.loadInboxRead(cursorName, d))

method postInboxCursor*(source: StandInDataSource; name: string; post: CursorPost;
                        done: CursorAnswerCallback) =
  ## A press posted to cursor `name`: held, failed, or answered at once
  ## (the `over` source moves its cursor when the post is answered).
  source.serve(slCursorPost, source.heldCursorPosts,
    StandInRequest(cursorName: name, post: post), done,
    proc(d: CursorAnswerCallback) =
      if source.over.isNil: procCall postInboxCursor(SnapshotDataSource(source), name, post, d)
      else: source.over.postInboxCursor(name, post, d))

method loadInboxItemDetail*(source: StandInDataSource; item: InboxItemRef;
                            done: ItemDetailCallback) =
  ## An item's page: held, failed, or answered at once.
  source.serve(slItemDetail, source.heldItemDetails, StandInRequest(item: item), done,
    proc(d: ItemDetailCallback) =
      if source.over.isNil:
        procCall loadInboxItemDetail(SnapshotDataSource(source), item, d)
      else: source.over.loadInboxItemDetail(item, d))

method submitAction*(source: StandInDataSource; action: OperatorAction;
                     done: ActionCallback) =
  ## The `over` source's answer, or the seam's "does not provide" answer
  ## (in this stand-in's label) when `noActions` or with no `over`.
  if source.noActions or source.over.isNil:
    procCall submitAction(AgentHarborDataSource(source), action, done)
  else: source.over.submitAction(action, done)

method subscribeProgress*(source: StandInDataSource;
                          callback: ProgressCallback): ProgressSubscription =
  ## The snapshot source's stream (it sends what `sendProgress` sends) or
  ## the `over` source's, or the seam's "does not provide" answer when
  ## `noProgressEvents`.
  if source.keepsProgressCallbacks: source.rawProgressCallbacks.add callback
  if source.noProgressEvents:
    procCall subscribeProgress(AgentHarborDataSource(source), callback)
  elif source.over.isNil:
    procCall subscribeProgress(SnapshotDataSource(source), callback)
  else: source.over.subscribeProgress(callback)

# What the stand-in neither holds nor fails: its own data's answer (the
# snapshot source's, or the seam's base), or the `over` source's.

method loadLifecycle*(source: StandInDataSource; done: LifecycleCallback) =
  if source.over.isNil: procCall loadLifecycle(SnapshotDataSource(source), done)
  else: source.over.loadLifecycle(done)

method loadPlans*(source: StandInDataSource; done: PlansCallback) =
  if source.over.isNil: procCall loadPlans(SnapshotDataSource(source), done)
  else: source.over.loadPlans(done)

method loadDiffs*(source: StandInDataSource; done: DiffsCallback) =
  if source.over.isNil: procCall loadDiffs(SnapshotDataSource(source), done)
  else: source.over.loadDiffs(done)

method loadTestRuns*(source: StandInDataSource; done: TestRunsCallback) =
  if source.over.isNil: procCall loadTestRuns(SnapshotDataSource(source), done)
  else: source.over.loadTestRuns(done)

method loadScenarioRuns*(source: StandInDataSource; done: ScenarioRunsCallback) =
  if source.over.isNil: procCall loadScenarioRuns(SnapshotDataSource(source), done)
  else: source.over.loadScenarioRuns(done)

method subscribeFleetFrames*(source: StandInDataSource;
                             callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] =
  if source.over.isNil: procCall subscribeFleetFrames(SnapshotDataSource(source), callback)
  else: source.over.subscribeFleetFrames(callback)

method subscribeResumes*(source: StandInDataSource;
                         callback: FeedCallback[ResumeEvent]): Subscription[ResumeEvent] =
  if source.over.isNil: procCall subscribeResumes(SnapshotDataSource(source), callback)
  else: source.over.subscribeResumes(callback)

method subscribeRecordings*(source: StandInDataSource;
                            callback: FeedCallback[RecordingEvent]): Subscription[RecordingEvent] =
  if source.over.isNil: procCall subscribeRecordings(SnapshotDataSource(source), callback)
  else: source.over.subscribeRecordings(callback)

method subscribeSessionResets*(source: StandInDataSource; sessionId: string;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  if source.over.isNil:
    procCall subscribeSessionResets(SnapshotDataSource(source), sessionId, callback)
  else: source.over.subscribeSessionResets(sessionId, callback)

method sessionConnection*(source: StandInDataSource; sessionId: string): SessionConnection =
  if source.over.isNil: procCall sessionConnection(SnapshotDataSource(source), sessionId)
  else: source.over.sessionConnection(sessionId)

method subscribeSessionConnection*(source: StandInDataSource; sessionId: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] =
  if source.over.isNil:
    procCall subscribeSessionConnection(SnapshotDataSource(source), sessionId, callback)
  else: source.over.subscribeSessionConnection(sessionId, callback)

method subscribeResets*(source: StandInDataSource;
                        callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  if source.over.isNil: procCall subscribeResets(SnapshotDataSource(source), callback)
  else: source.over.subscribeResets(callback)

method loadInbox*(source: StandInDataSource; done: InboxCallback) =
  if source.over.isNil: procCall loadInbox(SnapshotDataSource(source), done)
  else: source.over.loadInbox(done)

method subscribeInbox*(source: StandInDataSource;
                       callback: FeedCallback[InboxEvent]): Subscription[InboxEvent] =
  if source.over.isNil: procCall subscribeInbox(SnapshotDataSource(source), callback)
  else: source.over.subscribeInbox(callback)

method subscribeInboxNotices*(source: StandInDataSource;
    callback: FeedCallback[InboxNotice]): Subscription[InboxNotice] =
  if source.over.isNil: procCall subscribeInboxNotices(SnapshotDataSource(source), callback)
  else: source.over.subscribeInboxNotices(callback)

method loadTestRun*(source: StandInDataSource; id: string; done: TestRunCallback) =
  if source.over.isNil: procCall loadTestRun(SnapshotDataSource(source), id, done)
  else: source.over.loadTestRun(id, done)

method subscribeTestRun*(source: StandInDataSource; id: string;
    callback: FeedCallback[TestRunUpdate]): Subscription[TestRunUpdate] =
  if source.over.isNil: procCall subscribeTestRun(SnapshotDataSource(source), id, callback)
  else: source.over.subscribeTestRun(id, callback)

# ---------------------------------------------------------------------------
# The input-command stand-in
# ---------------------------------------------------------------------------

type
  StandInCommandSource* = ref object of ScriptedCommandSource
    ## The scripted command source, with its discovery answers held when
    ## `holdsDiscovery` is set.
    holdsDiscovery*: bool
    heldDiscoveries*: HeldCalls[seq[InputCommand]]
    discoverySurfaces: seq[string]

proc newStandInCommandSource*(commands: seq[InputCommand];
                              rowsFor: proc(command, text: string): seq[ResultRow] = nil;
                              label = "stand-in Agent Harbor commands";
                              holdsDiscovery = false): StandInCommandSource =
  StandInCommandSource(label: label, commands: commands, rowsFor: rowsFor,
                       holdsDiscovery: holdsDiscovery)

method discover*(s: StandInCommandSource; surface: string; done: DiscoveryCallback) =
  ## Held when `holdsDiscovery`; otherwise answered as the scripted source
  ## answers.
  if s.holdsDiscovery:
    s.heldDiscoveries.hold(done)
    s.discoverySurfaces.add surface
  else:
    procCall discover(ScriptedCommandSource(s), surface, done)

proc answerDiscovery*(s: StandInCommandSource; at: int) =
  ## Answers held discovery `at` as the scripted source would now: the
  ## commands it lists at this moment on the surface that call named (or
  ## its `unreachable` failure).
  let call = s.heldDiscoveries[at]
  procCall discover(ScriptedCommandSource(s), s.discoverySurfaces[at],
                    proc(answer: DataResult[seq[InputCommand]]) = call(answer))

proc failDiscovery*(s: StandInCommandSource; at: int; reason: string) =
  ## Fails held discovery `at` with `reason`.
  s.heldDiscoveries.fail(at, reason)
