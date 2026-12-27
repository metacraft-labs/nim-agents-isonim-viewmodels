## The data-source seam of the Agent Harbor viewmodels.
##
## Every Agent Harbor viewmodel in this package reads its data through an
## `AgentHarborDataSource`, never from a client or a file directly. Three
## kinds of source implement it:
##
## - the fixture source (`fixture_source.nim`), which replays data captured
##   from a real fleet and from real tool runs, so prototypes and tests are
##   deterministic;
## - the state sources below (`newPendingDataSource`, `newFailingDataSource`,
##   `newSnapshotDataSource`), which produce the states no capture can show:
##   a load that has not answered, a load that failed, an empty or synthetic
##   fleet;
## - later, a live source over `nim-agent-harbor`'s typed client. It answers
##   the same calls from the network; a viewmodel built on this seam does not
##   change when it is swapped in.
##
## Each load is asynchronous by contract: the source calls `done` exactly once,
## possibly before the load call returns (the fixture source does), possibly
## much later (a live source will), and possibly never (the pending source,
## which is what a hung server looks like). A viewmodel must therefore show a
## loading state between the call and the answer, and must not assume the
## answer arrives inside the call.
##
## Base methods answer with an error naming the missing capability, so a
## source that serves only part of the surface fails loudly and visibly
## rather than rendering an empty panel that looks like an empty fleet.
##
## Besides the loads, a source may deliver initiative progress events as they
## happen (`subscribeProgress`): a milestone's status changed in a plan. A
## subscriber is called once per event, for as long as its subscription is
## active, and answers what the event did to it (`ProgressDelivery`). The
## subscription is a handle the subscriber cancels (a viewmodel does so when
## it is disposed); once cancelled, the handle drops the subscriber's callback,
## so a source that delivers through the handle (`deliver`, `broadcast`)
## cannot reach the subscriber any more, and the attempt is counted on the
## handle and answered `pdRefused`.
##
## The same subscription pattern carries everything else a source delivers
## as it happens (`Subscription[T]`, `Subscribers[T]`, one `subscribe…`
## method per kind, each base method answering once that the source does not
## provide it):
##
## - `subscribeFleetFrames`: the fleet's frames (`FleetFrame`, nim-agents'
##   fleet-fold input) -- lifecycle frames, a new or changed session's
##   listing entry, and the events of each session's event stream;
## - `subscribeResumes`: the operator's input reached a waiting session
##   (`ResumeEvent`), what auto-switch moves on from;
## - `subscribeRecordings`: a recording of an initiative appeared or changed
##   state (`RecordingEvent`: loading, then ready or failed);
## - `subscribeResets`: the source started over (`StreamReset`): everything a
##   subscriber folded is void, and it reloads. A playback source sends one
##   when it seeks backwards; a live source may send one after it lost its
##   place in a feed.
##
## A viewmodel subscribes to the kinds it follows before it loads (so nothing
## falls between its load's answer and its subscription) and cancels when it
## is disposed.
##
## **A session's connection.** `sessionConnection` answers the state of the
## source's connection for one session's events now (`SessionConnection`:
## none, connecting, connected, reconnecting, disconnected, error), and
## `subscribeSessionConnection` delivers each change of it, scoped to that
## session as `subscribeSessionResets` is: the new state, after it changed,
## never the state the session already had and nothing on subscribing, so a
## subscriber reads the query first and then subscribes. A source that
## answers from what it holds (a capture, a playback) has no connection:
## the base answers `scNone` and its subscription never sends. The sources
## that follow sessions report their follows; the state sources report what
## they stand for (the pending source a connection that never delivers, the
## failing source an error), and the snapshot source what a story or a test
## sets (`setSessionConnection`).
##
## **Changes and the inbox.** A change's review record (`loadReviewRecord`), its
## diff relative to a base (`loadChangeDiff`, the file list; `loadFileDiff`, one
## file's hunks, loaded when a reader opens the file; and `loadFileContent`, one
## file read whole at a snapshot), the operator's inbox in the server's order
## (`loadInbox`, then its events through `subscribeInbox`), the inbox cursor the
## server keeps per user and cursor name, one item's page
## (`loadInboxItemDetail`), and the operator's actions (`submitAction`). An
## action is the only way anything is asked of a server: the base answers that
## the source does not provide it, so a source that has no way to send an action
## can never report one sent. The prototypes' sources answer actions from a
## script and never reach a server (`scripted_actions.nim`).
##
## **The inbox cursor.** Previous and Next walk a cursor the server keeps
## (`POST /api/v1/inbox/cursors/{name}/next` and `/prev`), and a press never
## waits for it: `loadInboxRead` answers the inbox with the cursor and the
## targets of its next presses (`GET /api/v1/inbox?cursor=<name>`; nim-agents'
## `InboxRead`), a viewmodel switches at once to the first target and posts
## the move behind it (`postInboxCursor`, with the version it held and the item
## it landed on), and `subscribeInboxNotices` delivers the inbox stream's
## notices (`resync`, and `changed` with the cursor moves made elsewhere), on
## which it reads again. nim-agents' `inbox_cursor` holds the shapes and the
## client's half (`FastCursor`); a view keeps no order and no stack of its own.
##
## **Test runs and links.** A change's tests on Agent Harbor's platforms: the
## platforms the fleet offers (`loadTestPlatforms`), one platform's catalog of
## the change's tests (`loadTestCatalog`), a session's test runs
## (`loadSessionTestRuns`), one run (`loadTestRun`) and its events as they
## happen (`subscribeTestRun`, which also says when the stream was lost and
## when it resumed); and the file links of a session's messages
## (`loadLinkSpans`). Their values are nim-agents' `test_runs` and
## `trace_links` records; this module does not re-export those modules (their
## names would shadow a consumer's own), so a caller that names their types
## imports them. Starting, cancelling, replaying and downloading are operator
## actions (`submitAction`). The base answers each read that the source does
## not provide it.

import std/[json, options]
import nim_agents/agent_harbor/[initiatives, fleet_fold, review_record,
                                change_diff, inbox, inbox_cursor,
                                operator_actions]
import nim_agents/agent_harbor/test_runs as domain_test_runs
import nim_agents/agent_harbor/trace_links as domain_trace_links
import ./records
import ./recording_switcher

export records, initiatives, fleet_fold, recording_switcher, review_record,
  change_diff, inbox, inbox_cursor, operator_actions

type
  DataResult*[T] = object
    ## The answer to one load: a value, or the reason there is none.
    ok*: bool
    value*: T
    error*: string
    missing*: bool
      ## With `ok` false: what was asked for does not exist at the source
      ## (an unknown session, a 404), rather than the read failing. A view
      ## says the thing cannot be loaded, not that the server failed.
    notProvided*: bool
      ## With `ok` false: the server has no route for what was asked, so
      ## this version of it does not provide it. A view says the part is not
      ## available, never that it is empty.
    sessionUnknown*: bool
      ## With `ok` false: the server does not know the session the read
      ## names (a change's diff); the panel's error is that the session was
      ## not found.
    stillCapturing*: bool
      ## With `ok` false: the server was still capturing the session's
      ## changes when the source stopped asking again.

  PlanFile* = object
    ## A milestone plan of a running campaign: the file's own text, unparsed.
    name*: string          ## file name, e.g. `….milestones.org`
    campaign*: string      ## human label of the campaign it plans
    text*: string

  BranchDiff* = object
    ## A branch's change against its base, as `git diff` prints it.
    name*: string
    repository*: string    ## repository label (not a URL)
    baseRef*: string
    headRef*: string
    baseCommit*: string
    headCommit*: string
    filesChanged*: int
    insertions*: int
    deletions*: int
    unifiedDiff*: string   ## the patch text (https://git-scm.com/docs/diff-format)

  TestRunCapture* = object
    ## One test run, kept in two shapes: the events the runner emitted
    ## (`ct test run --events` JSON lines) and the same run in the test-run
    ## event shape Agent Harbor's front-ends consume.
    name*: string
    description*: string
    runnerEventsJsonl*: string
    testRunEventsJson*: string

  ScenarioRunCapture* = object
    ## What an Agent Harbor server served while an agent ran a scenario file:
    ## the session as listed, and the session's event stream.
    name*: string
    scenario*: string      ## scenario file name
    sessionJson*: string
    eventsJson*: string

  FleetCallback* = proc(answer: DataResult[FleetSnapshot]) {.closure.}
  LifecycleCallback* = proc(answer: DataResult[seq[LifecycleFrame]]) {.closure.}
  EventsCallback* = proc(answer: DataResult[SessionEventHistory]) {.closure.}
  PlansCallback* = proc(answer: DataResult[seq[PlanFile]]) {.closure.}
  DiffsCallback* = proc(answer: DataResult[seq[BranchDiff]]) {.closure.}
  TestRunsCallback* = proc(answer: DataResult[seq[TestRunCapture]]) {.closure.}
  ScenarioRunsCallback* = proc(answer: DataResult[seq[ScenarioRunCapture]]) {.closure.}
  InitiativesCallback* = proc(answer: DataResult[seq[Initiative]]) {.closure.}

  ReviewScope* = object
    ## Which change a Changes panel reviews: a task (whose plan holds the
    ## review record) and the session whose diff is the Code tab.
    taskId*: string
    sessionId*: string

  SpecApprovalRequest* = object
    ## A feedback request open for approving one spec change: what makes a
    ## pending card's `Approve` available. A plan's record says only that the
    ## change is pending; the request is the server's.
    milestoneId*: string
    spec*: string
    feedbackId*: string

  UnavailableReason* = enum
    urNotServed       ## no route of the server carries the part
    urNotProvided     ## the part's route is absent from this server
    urCouldNotRead    ## the part's read failed
    urNotRecorded     ## the server holds no such record for the session

  UnavailablePart* = object
    ## A part of the review that the source cannot show, and why. `name` is
    ## the part as a reader says it (`the plan`, `implementation details`,
    ## `the branch's changes`).
    name*: string
    reason*: UnavailableReason

  TaskReview* = object
    ## The answer to `loadReviewRecord`: the record of the task's plan and
    ## the approval requests open for its spec changes. `hasPlan` false is a
    ## task with no plan: the panel shows only Code, and Spec Changes read
    ## from the diff. `hasPlan` false with parts `unavailable` is a plan the
    ## source cannot serve: all four tabs show, Tests and Implementation
    ## Details say they are not available, and so does the branch's record
    ## when it is one of them. `changes` is the session's branch,
    ## its committed change, when the source read it.
    record*: ReviewRecord
    hasPlan*: bool
    approvalRequests*: seq[SpecApprovalRequest]
    changes*: Option[BranchChanges]
    unavailable*: seq[UnavailablePart]

  DiffBase* = object
    ## What a change is shown against: `id` is what `loadChangeDiff` takes
    ## ("" is the merge base with the landing branch), `label` what the base
    ## selector says (`Since main`, `Session changes`, a branch name).
    id*: string
    label*: string

  SnapshotRef* = object
    ## A snapshot of a session's files as the session's file list names it:
    ## `id` is what `loadFileContent` takes, `contentId` the identity of the
    ## tree it holds. Both "" when the source does not say.
    id*: string
    contentId*: string

  SessionDiff* = object
    ## The answer to `loadChangeDiff`: the change's file list against `base`
    ## (its files' hunks are loaded one file at a time, `loadFileDiff`), and
    ## the bases the base selector offers. `snapshot` is the files the
    ## hunks' new line numbers count in, readable whole through
    ## `loadFileContent`; empty when the source does not name it.
    diff*: ChangeDiff
    base*: DiffBase
    bases*: seq[DiffBase]
    snapshot*: SnapshotRef

  ActionReceipt* = object
    ## The answer to a submitted action: the action as received (its
    ## secrets forgotten) and what the source said.
    action*: OperatorAction
    message*: string

  ReviewCallback* = proc(answer: DataResult[TaskReview]) {.closure.}
  SessionDiffCallback* = proc(answer: DataResult[SessionDiff]) {.closure.}
  FileDiffCallback* = proc(answer: DataResult[ChangedFile]) {.closure.}
  FileContentCallback* = proc(answer: DataResult[string]) {.closure.}
  InboxCallback* = proc(answer: DataResult[InboxSnapshot]) {.closure.}
  InboxReadCallback* = proc(answer: DataResult[InboxRead]) {.closure.}
  CursorAnswerCallback* = proc(answer: DataResult[CursorAnswer]) {.closure.}
  ItemDetailCallback* = proc(answer: DataResult[InboxItemDetail]) {.closure.}
  ActionCallback* = proc(answer: DataResult[ActionReceipt]) {.closure.}

  ProgressEvent* = object
    ## One initiative progress event: the milestone `milestoneId` of the
    ## initiative `initiativeId` now has the status `status`, as the plan
    ## writes it (`planned`, `in_progress`, `completed`, ...).
    ##
    ## With `hasCounts`, the event also carries the milestone's deliverable
    ## and test counts as the plan now reads them. A plan's scan reads a
    ## milestone's status and its counts together, and a status alone cannot
    ## keep them coherent: a milestone that was planned when the initiatives
    ## were loaded and completes later would otherwise read "completed" beside
    ## "0/2 deliverables". Without `hasCounts` the counts are left as they are.
    initiativeId*: string
    milestoneId*: string
    status*: string
    hasCounts*: bool
    deliverables*: DeliverableCounts
    verifications*: VerificationCounts

  ResumeEvent* = object
    ## The operator's input reached a waiting session (the session's events
    ## say so: `session_resumed`, `user_input`): it no longer waits.
    sessionId*: string
    atMs*: int64

  RecordingEvent* = object
    ## A recording of an initiative appeared, or its state changed (a
    ## recording loading turns ready, or fails). `entry.id` names it; an
    ## unknown id is a new recording, a known one is replaced.
    initiativeId*: string
    entry*: RecordingEntry

  StreamReset* = object
    ## The source started over: every frame and event delivered so far is
    ## void. A subscriber drops what it folded and loads again.
    atMs*: int64           ## the source's moment after the reset
    reason*: string

  SessionConnection* = enum
    ## The state of a source's connection for one session's events.
    scNone = "none"
      ## The source has no connection for sessions: it answers from what it
      ## holds (a capture, a playback).
    scConnecting = "connecting"
      ## The session's events are asked, and no connection for them has
      ## delivered yet.
    scConnected = "connected"
      ## The current connection has delivered.
    scReconnecting = "reconnecting"
      ## A connection ended or failed, or a session read once in a final
      ## state left it, and the source opens the next: it still follows the
      ## session.
    scDisconnected = "disconnected"
      ## The source does not follow the session: never asked, unfollowed,
      ## read once in a final state, unknown to the server, or the source is
      ## closed.
    scError = "error"
      ## The source stopped following the session because its events could
      ## not be read.

  ProgressDelivery* = enum
    ## What one delivered event did to its subscriber (for every kind of
    ## subscription, not only progress events).
    pdApplied = "applied"
      ## It changed the subscriber's state.
    pdUnchanged = "unchanged"
      ## It reached the subscriber and changed nothing (an initiative or
      ## milestone the subscriber does not hold, a status it already has, or
      ## an error answer).
    pdRefused = "refused"
      ## It did not reach a live subscriber: the subscription was cancelled
      ## (the subscriber disposed) before the event was delivered. Nothing
      ## moved.

  FeedCallback*[T] = proc(event: DataResult[T]): ProgressDelivery {.closure.}
    ## Called once per event. An error answer (`ok == false`) ends the
    ## stream: the source delivers nothing more on that subscription.

  Subscription*[T] = ref object
    ## A subscriber's handle on one kind of a source's events. `cancel` ends
    ## it; a source delivers through `deliver` (or `broadcast`), which
    ## reaches the subscriber only while the handle is active.
    callback: FeedCallback[T]
    cancelled: bool
    refused: int

  Subscribers*[T] = object
    ## The subscriptions a source holds for one kind, in the order they were
    ## made; the bookkeeping a source needs to implement a `subscribe…`
    ## method.
    subscriptions: seq[Subscription[T]]

  ProgressCallback* = FeedCallback[ProgressEvent]
  ProgressSubscription* = Subscription[ProgressEvent]
  ProgressSubscribers* = Subscribers[ProgressEvent]

  AgentHarborDataSource* = ref object of RootObj
    ## The interface. `label` names the source in a panel's chrome ("fleet
    ## snapshot, 2026-11-03 18:40 UTC", "live: <server>").
    label*: string

type
  TestRunUpdateKind* = enum
    truEvent = "event"         ## one event of the run's stream
    truLost = "lost"           ## the stream broke; the source is reconnecting
    truResumed = "resumed"     ## reconnected, resuming after the last event

  TestRunUpdate* = object
    ## What a test run's subscription delivers: an event of the run
    ## (`GET /api/v1/test-runs/{id}/events`, server-sent events resumable by
    ## their id), or that the stream was lost or resumed.
    kind*: TestRunUpdateKind
    testRunId*: string
    event*: domain_test_runs.TestRunEvent   ## truEvent
    reason*: string                         ## truLost: why, as the source says

  MessageLinkSpans* = object
    ## The file links of one message of a session: the message is the
    ## session's event at `ordinal` (its 1-based place in the session's
    ## history), and `spans` are byte ranges of its text with their targets
    ## (nim-agents' `linkSpansFromJson`).
    ordinal*: int
    spans*: seq[domain_trace_links.FileLinkSpan]

  TestPlatformsCallback* = proc(answer: DataResult[seq[domain_test_runs.PlatformOffer]]) {.closure.}
  TestCatalogCallback* = proc(answer: DataResult[domain_test_runs.PlatformCatalog]) {.closure.}
  SessionTestRunsCallback* = proc(answer: DataResult[seq[domain_test_runs.TestRunState]]) {.closure.}
  TestRunCallback* = proc(answer: DataResult[domain_test_runs.TestRunState]) {.closure.}
  LinkSpansCallback* = proc(answer: DataResult[seq[MessageLinkSpans]]) {.closure.}

proc success*[T](value: T): DataResult[T] =
  DataResult[T](ok: true, value: value)

proc failure*[T](error: string): DataResult[T] =
  DataResult[T](ok: false, error: error)

proc missingResult*[T](reason: string): DataResult[T] =
  ## The answer for something the source does not hold (`missing`).
  DataResult[T](ok: false, error: reason, missing: true)

proc notProvidedResult*[T](reason: string): DataResult[T] =
  ## The answer for a read whose route this server does not have
  ## (`notProvided`).
  DataResult[T](ok: false, error: reason, notProvided: true)

proc sessionUnknownResult*[T](reason: string): DataResult[T] =
  ## The answer for a read of a session the server does not know
  ## (`sessionUnknown`).
  DataResult[T](ok: false, error: reason, sessionUnknown: true)

proc unsupported(source: AgentHarborDataSource; what: string): string =
  "the data source '" & source.label & "' does not provide " & what

method loadFleet*(source: AgentHarborDataSource; done: FleetCallback) {.base.} =
  ## The session listing (`GET /api/v1/sessions`).
  done(failure[FleetSnapshot](source.unsupported("the session list")))

method loadLifecycle*(source: AgentHarborDataSource;
                      done: LifecycleCallback) {.base.} =
  ## The lifecycle feed, as frames (`GET /api/v1/session-lifecycle/events`).
  done(failure[seq[LifecycleFrame]](source.unsupported("the lifecycle feed")))

method loadSessionEvents*(source: AgentHarborDataSource; sessionId: string;
                          done: EventsCallback) {.base.} =
  ## One session's event history (`GET /api/v1/sessions/{id}/events/history`):
  ## each event's line (`events`, newest first) and, where the source has
  ## them, the events themselves (`rawEvents`, oldest first), which a view
  ## that shows each event's details folds. A session the source does not
  ## hold is answered `missing`.
  done(failure[SessionEventHistory](source.unsupported("session events")))

method loadPlans*(source: AgentHarborDataSource; done: PlansCallback) {.base.} =
  done(failure[seq[PlanFile]](source.unsupported("campaign plans")))

method loadDiffs*(source: AgentHarborDataSource; done: DiffsCallback) {.base.} =
  done(failure[seq[BranchDiff]](source.unsupported("branch diffs")))

method loadTestRuns*(source: AgentHarborDataSource;
                     done: TestRunsCallback) {.base.} =
  done(failure[seq[TestRunCapture]](source.unsupported("test runs")))

method loadScenarioRuns*(source: AgentHarborDataSource;
                         done: ScenarioRunsCallback) {.base.} =
  done(failure[seq[ScenarioRunCapture]](source.unsupported("scenario runs")))

method loadInitiatives*(source: AgentHarborDataSource;
                        done: InitiativesCallback) {.base.} =
  ## The running plans the server knows, each with its progress and the
  ## sessions launched for it (the proposed `GET /api/v1/initiatives`).
  done(failure[seq[Initiative]](source.unsupported("initiatives")))

# ---------------------------------------------------------------------------
# Progress events
# ---------------------------------------------------------------------------

proc newSubscription*[T](callback: FeedCallback[T]): Subscription[T] =
  ## An active subscription that delivers to `callback`.
  Subscription[T](callback: callback)

proc newProgressSubscription*(callback: ProgressCallback): ProgressSubscription =
  ## An active progress subscription that delivers to `callback`.
  newSubscription[ProgressEvent](callback)

proc active*[T](subscription: Subscription[T]): bool =
  ## True until the subscription is cancelled or its stream ended.
  not subscription.isNil and not subscription.cancelled

proc refused*[T](subscription: Subscription[T]): int =
  ## How many deliveries were attempted after the subscription ended; none of
  ## them reached the subscriber.
  if subscription.isNil: 0 else: subscription.refused

proc cancel*[T](subscription: Subscription[T]) =
  ## Ends the subscription; idempotent. The callback is dropped, so nothing
  ## delivered through the handle afterwards can reach the subscriber, and
  ## the source no longer keeps the subscriber alive.
  if subscription.isNil: return
  subscription.cancelled = true
  subscription.callback = nil

proc deliver*[T](subscription: Subscription[T];
                 event: DataResult[T]): ProgressDelivery =
  ## Delivers one answer. On an ended subscription it calls nothing, counts
  ## the attempt (`refused`) and answers `pdRefused`. An error answer is
  ## delivered and then ends the subscription.
  if not subscription.active:
    if not subscription.isNil: inc subscription.refused
    return pdRefused
  let callback = subscription.callback
  if not event.ok: subscription.cancel()
  callback(event)

proc endedSubscription*[T](callback: FeedCallback[T];
                           error: string): Subscription[T] =
  ## Answers `callback` once with `error` and returns the ended subscription:
  ## what a source that cannot deliver this kind of event returns.
  result = newSubscription[T](callback)
  discard result.deliver(failure[T](error))

proc endedProgressSubscription*(callback: ProgressCallback;
                                error: string): ProgressSubscription =
  ## `endedSubscription` for progress events.
  endedSubscription[ProgressEvent](callback, error)

proc closedSubscription*[T](): Subscription[T] =
  ## An ended subscription that never delivers: what a closed source returns
  ## to a subscriber that comes after the close. It reads `active == false`
  ## at once and, unlike `endedSubscription`, answers nothing, since nothing
  ## is delivered after a source closes. The source does not hold it.
  Subscription[T](cancelled: true)

proc prune[T](subscribers: var Subscribers[T]) =
  var kept: seq[Subscription[T]]
  for subscription in subscribers.subscriptions:
    if subscription.active: kept.add subscription
  subscribers.subscriptions = kept

proc subscribe*[T](subscribers: var Subscribers[T];
                   callback: FeedCallback[T]): Subscription[T] =
  ## A new active subscription, held until it ends. Ended subscriptions are
  ## dropped first, so a source that never sends does not accumulate the
  ## handles of subscribers that came and went.
  subscribers.prune()
  result = newSubscription[T](callback)
  subscribers.subscriptions.add result

proc endAll*[T](subscribers: var Subscribers[T]) =
  ## Ends every subscription held and forgets them: what a source does to
  ## its subscribers when it closes. Each handle then reads `active == false`
  ## (its stream ended), and nothing delivered through it reaches its
  ## subscriber; a later `cancel` on it does nothing, since `cancel` is
  ## idempotent. Safe inside a delivery: `deliver` has already taken the
  ## callback it is calling.
  for subscription in subscribers.subscriptions:
    subscription.cancel()
  subscribers.subscriptions = @[]

proc activeCount*[T](subscribers: Subscribers[T]): int =
  ## The subscriptions still active.
  for subscription in subscribers.subscriptions:
    if subscription.active: inc result

proc broadcast*[T](subscribers: var Subscribers[T];
                   event: DataResult[T]): seq[ProgressDelivery] =
  ## Delivers one answer to every active subscription, in subscription order,
  ## and returns what it did to each. Ended subscriptions are dropped first,
  ## so a cancelled subscriber is never called. A subscriber that cancels
  ## another during the delivery is honoured: the other is refused, not
  ## called. A subscription made during the delivery does not receive it.
  subscribers.prune()
  let current = subscribers.subscriptions
  for subscription in current:
    result.add subscription.deliver(event)
  subscribers.prune()

proc applyProgressEvent*(initiatives: var seq[Initiative];
                         event: ProgressEvent): bool =
  ## Applies one progress event to the initiative it names, through
  ## nim-agents' `applyMilestoneStatus` (the reducer every count derives
  ## from). True when it changed something; an unknown initiative or
  ## milestone, or a repeated status, changes nothing.
  ## An event that carries counts (`hasCounts`) also sets the milestone's
  ## deliverable and test counts; it changed something when either its status
  ## or its counts did.
  for initiative in initiatives.mitems:
    if initiative.id == event.initiativeId:
      result = initiative.progress.applyMilestoneStatus(event.milestoneId,
                                                        event.status)
      if event.hasCounts:
        for m in initiative.progress.milestones.mitems:
          if m.id == event.milestoneId and
              (m.deliverables != event.deliverables or
               m.verifications != event.verifications):
            m.deliverables = event.deliverables
            m.verifications = event.verifications
            result = true
      return
  false

method subscribeProgress*(source: AgentHarborDataSource;
                          callback: ProgressCallback): ProgressSubscription {.base.} =
  ## Initiative progress events as they happen (a milestone's status changed
  ## in a plan; the proposed initiative event stream). Returns the
  ## subscription, which the subscriber cancels when it no longer wants the
  ## events. The base answers `callback` once with an error naming the
  ## missing capability and returns an ended subscription.
  endedProgressSubscription(callback, source.unsupported("progress events"))

method subscribeFleetFrames*(source: AgentHarborDataSource;
                             callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] {.base.} =
  ## The fleet's frames as they happen: lifecycle frames
  ## (`GET /api/v1/session-lifecycle/events`), a new or changed session's
  ## listing entry, and each session's events (its event stream), in the
  ## order they happened. The base answers once that the source does not
  ## provide them.
  endedSubscription[FleetFrame](callback, source.unsupported("fleet frames"))

method subscribeResumes*(source: AgentHarborDataSource;
                         callback: FeedCallback[ResumeEvent]): Subscription[ResumeEvent] {.base.} =
  ## Waiting sessions resumed by the operator's input, as it reaches them.
  ## The base answers once that the source does not provide them.
  endedSubscription[ResumeEvent](callback, source.unsupported("session resumes"))

method subscribeRecordings*(source: AgentHarborDataSource;
                            callback: FeedCallback[RecordingEvent]): Subscription[RecordingEvent] {.base.} =
  ## The recordings of each initiative as they appear and change state. A
  ## source that holds recordings delivers the state of each one it holds at
  ## once, on subscribing, then every change. The base answers once that the
  ## source does not provide them.
  endedSubscription[RecordingEvent](callback, source.unsupported("recording states"))

method subscribeSessionResets*(source: AgentHarborDataSource; sessionId: string;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] {.base.} =
  ## Told when the source reads session `sessionId`'s events again from the
  ## session's start: what the subscriber folded of that session is void and
  ## it loads the session again. Scoped to the one session: no other view of
  ## the source starts over. The base never sends one (a source that does
  ## not follow sessions' events never reads one again); the subscription
  ## stays active, so a subscriber sees nothing, not an error.
  var none: Subscribers[StreamReset]
  none.subscribe(callback)

method sessionConnection*(source: AgentHarborDataSource;
                          sessionId: string): SessionConnection {.base.} =
  ## The state of the source's connection for session `sessionId`'s events
  ## now. The base has none: `scNone`.
  scNone

method subscribeSessionConnection*(source: AgentHarborDataSource; sessionId: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] {.base.} =
  ## Told each time the state of the source's connection for session
  ## `sessionId` changes: the new state, after the change. Nothing is sent
  ## on subscribing (read `sessionConnection` first) and never an error
  ## answer. The base's state never changes, so it never sends; the
  ## subscription stays active, so a subscriber sees nothing, not an error.
  var none: Subscribers[SessionConnection]
  none.subscribe(callback)

method subscribeResets*(source: AgentHarborDataSource;
                        callback: FeedCallback[StreamReset]): Subscription[StreamReset] {.base.} =
  ## Told when the source starts over (a playback source seeking backwards):
  ## everything delivered so far is void and the subscriber loads again. The
  ## base answers once that the source does not provide resets: it never
  ## starts over.
  endedSubscription[StreamReset](callback, source.unsupported("stream resets"))

# ---------------------------------------------------------------------------
# Changes and the inbox
# ---------------------------------------------------------------------------

const MergeBase* = ""
  ## `DiffBase.id` of the merge base with the landing branch.

method loadReviewRecord*(source: AgentHarborDataSource; scope: ReviewScope;
                         done: ReviewCallback) {.base.} =
  ## The review record of a task's plan (the proposed
  ## `GET /api/v1/tasks/{id}/review-record`); `missing` for a task the source
  ## does not hold.
  done(failure[TaskReview](source.unsupported("review records")))

method loadChangeDiff*(source: AgentHarborDataSource; sessionId: string;
                       base: string; done: SessionDiffCallback) {.base.} =
  ## A session's change against `base` (`MergeBase`, or an id of
  ## `SessionDiff.bases`), as a file list with totals and no hunks (the
  ## proposed `GET /api/v1/sessions/{id}/diff?base=<rev>`); `missing` for a
  ## session the source does not hold.
  done(failure[SessionDiff](source.unsupported("change diffs")))

method loadFileDiff*(source: AgentHarborDataSource; sessionId, base,
                     path: string; done: FileDiffCallback) {.base.} =
  ## One file of that change, with its hunks; `missing` for a path the change
  ## does not touch.
  done(failure[ChangedFile](source.unsupported("file diffs")))

method loadFileContent*(source: AgentHarborDataSource; sessionId, path,
                        snapshotId: string; done: FileContentCallback) {.base.} =
  ## One file of a session read whole, as raw text, at `snapshotId` (a
  ## `SnapshotRef.id` or `contentId` of the session's file list; "" reads
  ## the session's head), from
  ## `GET /api/v1/sessions/{id}/files/content/{filePath}?snapshotId=<id>`;
  ## `missing` for a file the snapshot does not hold.
  done(failure[string](source.unsupported("file contents")))

method loadInbox*(source: AgentHarborDataSource; done: InboxCallback) {.base.} =
  ## The operator's inbox, in the server's order (`GET /api/v1/inbox`).
  done(failure[InboxSnapshot](source.unsupported("the inbox")))

method subscribeInbox*(source: AgentHarborDataSource;
                       callback: FeedCallback[InboxEvent]): Subscription[InboxEvent] {.base.} =
  ## The inbox's changes as they happen (the proposed
  ## `GET /api/v1/inbox/events`): an item added, updated or resolved, and the
  ## order after it. The base answers once that the source does not provide
  ## them.
  endedSubscription[InboxEvent](callback, source.unsupported("inbox events"))

proc inboxReadResult*(ok: bool; text: string): DataResult[InboxRead] =
  ## A read's answer as a source's worker or host carries it: `ok`, then the
  ## JSON body or the error. An unreadable body is an error, never an empty
  ## inbox.
  if not ok: return failure[InboxRead](text)
  try:
    success(inboxReadFromJson(parseJson(text)))
  except:
    # A bare `except`: on the JavaScript backend `parseJson` throws the
    # engine's own `SyntaxError`, which no Nim exception type catches.
    failure[InboxRead]("unreadable inbox: " & getCurrentExceptionMsg())

proc cursorAnswerResult*(ok: bool; text: string): DataResult[CursorAnswer] =
  ## A cursor post's answer as a source's worker or host carries it, as
  ## `inboxReadResult`.
  if not ok: return failure[CursorAnswer](text)
  try:
    success(cursorAnswerFromJson(parseJson(text)))
  except:
    failure[CursorAnswer]("unreadable cursor answer: " & getCurrentExceptionMsg())

method loadInboxRead*(source: AgentHarborDataSource; cursorName: string;
                      done: InboxReadCallback) {.base.} =
  ## The inbox with the cursor `cursorName` and the targets of its next
  ## presses (`GET /api/v1/inbox?cursor=<name>`), so a front-end that opens
  ## later joins the walk where it is. The base answers `loadInbox`'s inbox
  ## with the cursor unknown: a press then waits for the move's answer.
  loadInbox(source, proc(answer: DataResult[InboxSnapshot]) =
    if answer.ok: done(success(InboxRead(snapshot: answer.value)))
    else: done(DataResult[InboxRead](ok: false, error: answer.error,
                                     missing: answer.missing)))

method postInboxCursor*(source: AgentHarborDataSource; name: string;
                        post: CursorPost; done: CursorAnswerCallback) {.base.} =
  ## Moves the cursor `name` (`POST /api/v1/inbox/cursors/{name}/next` or
  ## `/prev`, with the version the front-end held and the item it switched
  ## to) and answers where the server put it, with the targets of the next
  ## presses.
  done(failure[CursorAnswer](source.unsupported("inbox cursors")))

method subscribeInboxNotices*(source: AgentHarborDataSource;
    callback: FeedCallback[InboxNotice]): Subscription[InboxNotice] {.base.} =
  ## The inbox stream's notices (`GET /api/v1/inbox/events`): `resync`, and
  ## `changed` with what entered or left and the cursor moves made elsewhere.
  ## A notice carries no items; a viewmodel reads the inbox again on it.
  endedSubscription[InboxNotice](callback, source.unsupported("inbox notices"))

method loadInboxItemDetail*(source: AgentHarborDataSource; item: InboxItemRef;
                            done: ItemDetailCallback) {.base.} =
  ## One item's page (a proposed read); `missing` for an item the source
  ## does not hold.
  done(failure[InboxItemDetail](source.unsupported("inbox item pages")))

method decidesApprovalRequests*(source: AgentHarborDataSource): bool {.base.} =
  ## Whether the source decides an agent's approval request itself, through
  ## a decider its host supplied (nim-agents `approval_requests`; agent-harbor
  ## APR-AREQ12). The base does not: such a request is decided in Agent
  ## Harbor's own UI, and a view hands it off there.
  false

method submitAction*(source: AgentHarborDataSource; action: OperatorAction;
                     done: ActionCallback) {.base.} =
  ## Asks the server to do what the operator pressed (`routeOf` names the
  ## route). The base sends nothing and answers that the source does not
  ## provide actions: a view then shows the press as failed, never as sent.
  done(failure[ActionReceipt](source.unsupported("operator actions")))

# ---------------------------------------------------------------------------
# Test runs and links
# ---------------------------------------------------------------------------

method loadTestPlatforms*(source: AgentHarborDataSource;
                          done: TestPlatformsCallback) {.base.} =
  ## The platforms the fleet offers, each with the backends and runners that
  ## serve it and whether each can record (the proposed
  ## `GET /api/v1/test-platforms`).
  done(failure[seq[domain_test_runs.PlatformOffer]](source.unsupported("test platforms")))

method loadTestCatalog*(source: AgentHarborDataSource; change: string;
                        platform: seq[string]; done: TestCatalogCallback) {.base.} =
  ## One platform's catalog of the tests of `change` (the session whose
  ## change is tested; the server resolves its source), or that the
  ## platform is still discovering them, or why discovery failed (the
  ## proposed `GET /api/v1/test-catalog?source=…&platform=…`). `platform`
  ## is the platform's features.
  done(failure[domain_test_runs.PlatformCatalog](source.unsupported("test catalogs")))

method loadSessionTestRuns*(source: AgentHarborDataSource; sessionId: string;
                            done: SessionTestRunsCallback) {.base.} =
  ## The session's test runs, oldest first, each as its state so far (the
  ## proposed `GET /api/v1/sessions/{id}/test-runs`). A run's `startedMs` is
  ## on the session's clock (milliseconds since the session started), as its
  ## events' timestamps are.
  done(failure[seq[domain_test_runs.TestRunState]](source.unsupported("test runs")))

method loadTestRun*(source: AgentHarborDataSource; id: string;
                    done: TestRunCallback) {.base.} =
  ## One run's state (the proposed `GET /api/v1/test-runs/{id}`); `missing`
  ## for a run the source does not hold.
  done(failure[domain_test_runs.TestRunState](source.unsupported("test runs")))

method subscribeTestRun*(source: AgentHarborDataSource; id: string;
                         callback: FeedCallback[TestRunUpdate]): Subscription[TestRunUpdate] {.base.} =
  ## The run's events as they happen (the proposed
  ## `GET /api/v1/test-runs/{id}/events`), and the stream's losses and
  ## resumptions. The base answers once that the source does not provide
  ## them.
  endedSubscription[TestRunUpdate](callback, source.unsupported("test-run events"))

method loadLinkSpans*(source: AgentHarborDataSource; sessionId: string;
                      done: LinkSpansCallback) {.base.} =
  ## The file links of the session's messages (its link-span events). A
  ## view without them draws no file links, and says nothing went wrong.
  done(failure[seq[MessageLinkSpans]](source.unsupported("link spans")))

# ---------------------------------------------------------------------------
# State sources: the states no capture shows
# ---------------------------------------------------------------------------

type
  PendingDataSource* = ref object of AgentHarborDataSource
    ## Never answers: a server that accepted the request and has not replied.
    ## Holds the callbacks so a test can prove none was called.
    pendingFleet*: seq[FleetCallback]
    pendingInitiatives*: seq[InitiativesCallback]
    pendingReviews*: seq[ReviewCallback]
    pendingDiffs*: seq[SessionDiffCallback]
    pendingInbox*: seq[InboxCallback]
    pendingActions*: seq[ActionCallback]
    pendingTestPlatforms*: seq[TestPlatformsCallback]
    pendingSessionTestRuns*: seq[SessionTestRunsCallback]
    pendingItemDetails*: seq[ItemDetailCallback]
    inboxSubscribers*: Subscribers[InboxEvent]
    progressSubscribers*: ProgressSubscribers
      ## Accepted and never sent to: a server whose event stream is open and
      ## silent.

  FailingDataSource* = ref object of AgentHarborDataSource
    ## Answers every load with the same error.
    error*: string

  SnapshotDataSource* = ref object of AgentHarborDataSource
    ## Answers the session list with a given snapshot (an empty fleet, or a
    ## synthetic one larger than any capture), the initiatives with given
    ## ones, and a session's event history with given events
    ## (`sessionEvents`, each session's events oldest first; a session it
    ## does not hold is answered `missing`). Its progress stream sends only
    ## what the host sends through it (`sendProgress`); left alone, it never
    ## sends.
    snapshot*: FleetSnapshot
    initiatives*: seq[Initiative]
    sessionEvents*: seq[(string, seq[JsonNode])]
    progressSubscribers*: ProgressSubscribers
    connections: seq[(string, SessionConnection)]
      ## Each session's connection state a story or a test set
      ## (`setSessionConnection`); `scNone` for any other.
    connectionSubscribers: seq[(string, Subscribers[SessionConnection])]

  TimelineDataSource* = ref object of SnapshotDataSource
    ## A `SnapshotDataSource` that also has a fleet-frame stream, which sends
    ## only what the host sends through it (`sendFrame`): one session's
    ## events arriving after its history was read, for the timeline's
    ## stories and tests.
    frameSubscribers*: Subscribers[FleetFrame]

proc newPendingDataSource*(label = "waiting for the server"): PendingDataSource =
  PendingDataSource(label: label)

method loadFleet*(source: PendingDataSource; done: FleetCallback) =
  source.pendingFleet.add(done)

method loadLifecycle*(source: PendingDataSource; done: LifecycleCallback) =
  discard

method loadSessionEvents*(source: PendingDataSource; sessionId: string;
                          done: EventsCallback) =
  discard

method sessionConnection*(source: PendingDataSource;
                          sessionId: string): SessionConnection =
  ## A server that never answers: every session's connection is being
  ## opened and never delivers. It never changes, so the base subscription
  ## (which never sends) is right.
  scConnecting

method loadInitiatives*(source: PendingDataSource; done: InitiativesCallback) =
  source.pendingInitiatives.add(done)

method subscribeProgress*(source: PendingDataSource;
                          callback: ProgressCallback): ProgressSubscription =
  ## Accepted; never sends.
  source.progressSubscribers.subscribe(callback)

method loadReviewRecord*(source: PendingDataSource; scope: ReviewScope;
                         done: ReviewCallback) =
  source.pendingReviews.add done

method loadChangeDiff*(source: PendingDataSource; sessionId, base: string;
                       done: SessionDiffCallback) =
  source.pendingDiffs.add done

method loadInbox*(source: PendingDataSource; done: InboxCallback) =
  source.pendingInbox.add done

method subscribeInbox*(source: PendingDataSource;
                       callback: FeedCallback[InboxEvent]): Subscription[InboxEvent] =
  ## Accepted; never sends.
  source.inboxSubscribers.subscribe(callback)

method postInboxCursor*(source: PendingDataSource; name: string;
                        post: CursorPost; done: CursorAnswerCallback) =
  discard

method loadInboxItemDetail*(source: PendingDataSource; item: InboxItemRef;
                            done: ItemDetailCallback) =
  source.pendingItemDetails.add done

method loadFileDiff*(source: PendingDataSource; sessionId, base, path: string;
                     done: FileDiffCallback) =
  discard

method loadFileContent*(source: PendingDataSource; sessionId, path,
                        snapshotId: string; done: FileContentCallback) =
  discard

method submitAction*(source: PendingDataSource; action: OperatorAction;
                     done: ActionCallback) =
  ## Accepted; never answered: an action that stays `submitting`.
  source.pendingActions.add done

method loadTestPlatforms*(source: PendingDataSource; done: TestPlatformsCallback) =
  source.pendingTestPlatforms.add done

method loadTestCatalog*(source: PendingDataSource; change: string;
                        platform: seq[string]; done: TestCatalogCallback) =
  discard

method loadSessionTestRuns*(source: PendingDataSource; sessionId: string;
                            done: SessionTestRunsCallback) =
  source.pendingSessionTestRuns.add done

method loadTestRun*(source: PendingDataSource; id: string; done: TestRunCallback) =
  discard

method loadLinkSpans*(source: PendingDataSource; sessionId: string;
                      done: LinkSpansCallback) =
  discard

proc newFailingDataSource*(error: string;
                           label = "unreachable server"): FailingDataSource =
  FailingDataSource(label: label, error: error)

method loadFleet*(source: FailingDataSource; done: FleetCallback) =
  done(failure[FleetSnapshot](source.error))

method loadLifecycle*(source: FailingDataSource; done: LifecycleCallback) =
  done(failure[seq[LifecycleFrame]](source.error))

method loadSessionEvents*(source: FailingDataSource; sessionId: string;
                          done: EventsCallback) =
  done(failure[SessionEventHistory](source.error))

method sessionConnection*(source: FailingDataSource;
                          sessionId: string): SessionConnection =
  ## Every read fails: every session's events could not be read. It never
  ## changes, so the base subscription (which never sends) is right.
  scError

method loadInitiatives*(source: FailingDataSource; done: InitiativesCallback) =
  done(failure[seq[Initiative]](source.error))

method subscribeProgress*(source: FailingDataSource;
                          callback: ProgressCallback): ProgressSubscription =
  ## Answers once with the source's error; the subscription is ended.
  endedProgressSubscription(callback, source.error)

method subscribeFleetFrames*(source: FailingDataSource;
                             callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] =
  endedSubscription[FleetFrame](callback, source.error)

method subscribeResumes*(source: FailingDataSource;
                         callback: FeedCallback[ResumeEvent]): Subscription[ResumeEvent] =
  endedSubscription[ResumeEvent](callback, source.error)

method subscribeRecordings*(source: FailingDataSource;
                            callback: FeedCallback[RecordingEvent]): Subscription[RecordingEvent] =
  endedSubscription[RecordingEvent](callback, source.error)

method subscribeResets*(source: FailingDataSource;
                        callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  endedSubscription[StreamReset](callback, source.error)

method loadReviewRecord*(source: FailingDataSource; scope: ReviewScope;
                         done: ReviewCallback) =
  done(failure[TaskReview](source.error))

method loadChangeDiff*(source: FailingDataSource; sessionId, base: string;
                       done: SessionDiffCallback) =
  done(failure[SessionDiff](source.error))

method loadFileDiff*(source: FailingDataSource; sessionId, base, path: string;
                     done: FileDiffCallback) =
  done(failure[ChangedFile](source.error))

method loadFileContent*(source: FailingDataSource; sessionId, path,
                        snapshotId: string; done: FileContentCallback) =
  done(failure[string](source.error))

method loadInbox*(source: FailingDataSource; done: InboxCallback) =
  done(failure[InboxSnapshot](source.error))

method subscribeInbox*(source: FailingDataSource;
                       callback: FeedCallback[InboxEvent]): Subscription[InboxEvent] =
  endedSubscription[InboxEvent](callback, source.error)

method postInboxCursor*(source: FailingDataSource; name: string;
                        post: CursorPost; done: CursorAnswerCallback) =
  done(failure[CursorAnswer](source.error))

method loadInboxItemDetail*(source: FailingDataSource; item: InboxItemRef;
                            done: ItemDetailCallback) =
  done(failure[InboxItemDetail](source.error))

method submitAction*(source: FailingDataSource; action: OperatorAction;
                     done: ActionCallback) =
  done(failure[ActionReceipt](source.error))

method loadTestPlatforms*(source: FailingDataSource; done: TestPlatformsCallback) =
  done(failure[seq[domain_test_runs.PlatformOffer]](source.error))

method loadTestCatalog*(source: FailingDataSource; change: string;
                        platform: seq[string]; done: TestCatalogCallback) =
  done(failure[domain_test_runs.PlatformCatalog](source.error))

method loadSessionTestRuns*(source: FailingDataSource; sessionId: string;
                            done: SessionTestRunsCallback) =
  done(failure[seq[domain_test_runs.TestRunState]](source.error))

method loadTestRun*(source: FailingDataSource; id: string; done: TestRunCallback) =
  done(failure[domain_test_runs.TestRunState](source.error))

method subscribeTestRun*(source: FailingDataSource; id: string;
                         callback: FeedCallback[TestRunUpdate]): Subscription[TestRunUpdate] =
  endedSubscription[TestRunUpdate](callback, source.error)

method loadLinkSpans*(source: FailingDataSource; sessionId: string;
                      done: LinkSpansCallback) =
  done(failure[seq[MessageLinkSpans]](source.error))

proc newSnapshotDataSource*(snapshot: FleetSnapshot;
                            label = "synthetic fleet";
                            initiatives: seq[Initiative] = @[]): SnapshotDataSource =
  SnapshotDataSource(label: label, snapshot: snapshot, initiatives: initiatives)

method loadFleet*(source: SnapshotDataSource; done: FleetCallback) =
  done(success(source.snapshot))

method loadInitiatives*(source: SnapshotDataSource; done: InitiativesCallback) =
  done(success(source.initiatives))

proc historyOf*(sessionId: string; eventsOldestFirst: openArray[JsonNode];
                startMs = 0'i64): SessionEventHistory =
  ## A session's event history as a server answers it: the events' lines
  ## newest first (timestamps placed by `startMs`, the session's start), and
  ## the events themselves oldest first.
  result = SessionEventHistory(sessionId: sessionId,
                               totalCount: eventsOldestFirst.len)
  for i in countdown(eventsOldestFirst.high, 0):
    var line = activityFromJson(eventsOldestFirst[i])
    line.timestampMs = startMs + eventsOldestFirst[i]{"timestamp"}.getBiggestInt(0).int64 div 1000
    result.events.add line
  for event in eventsOldestFirst: result.rawEvents.add event

method loadSessionEvents*(source: SnapshotDataSource; sessionId: string;
                          done: EventsCallback) =
  ## The session's given events; `missing` for a session it does not hold.
  for (id, events) in source.sessionEvents:
    if id == sessionId:
      done(success(historyOf(sessionId, events)))
      return
  done(missingResult[SessionEventHistory]("no session " & sessionId &
                                          " in " & source.label))

method sessionConnection*(source: SnapshotDataSource;
                          sessionId: string): SessionConnection =
  ## The state set for the session (`setSessionConnection`), `scNone` until
  ## one is.
  for (id, state) in source.connections:
    if id == sessionId: return state
  scNone

method subscribeSessionConnection*(source: SnapshotDataSource; sessionId: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] =
  ## Accepted; sends the changes `setSessionConnection` makes to the
  ## session's state.
  for entry in source.connectionSubscribers.mitems:
    if entry[0] == sessionId: return entry[1].subscribe(callback)
  var subscribers: Subscribers[SessionConnection]
  result = subscribers.subscribe(callback)
  source.connectionSubscribers.add (sessionId, subscribers)

proc setSessionConnection*(source: SnapshotDataSource; sessionId: string;
                           state: SessionConnection): seq[ProgressDelivery] =
  ## Sets the state of the source's connection for session `sessionId`, as
  ## a story or a test stages it: a later `sessionConnection` answers it
  ## and, when it changed, it is delivered to that session's active
  ## subscribers, in subscription order. Returns what it did to each (none
  ## when it did not change). It never sleeps and reaches no server.
  var found = false
  for entry in source.connections.mitems:
    if entry[0] == sessionId:
      if entry[1] == state: return
      entry[1] = state
      found = true
  if not found:
    if state == scNone: return
    source.connections.add (sessionId, state)
  # A copy of the session's subscribers: a subscriber that subscribes
  # during the delivery cannot move the list being delivered to.
  var subscribers: Subscribers[SessionConnection]
  for entry in source.connectionSubscribers:
    if entry[0] == sessionId: subscribers = entry[1]
  subscribers.broadcast(success(state))

proc newTimelineDataSource*(sessionEvents: seq[(string, seq[JsonNode])];
                            label = "invented timeline"): TimelineDataSource =
  ## Serves each session's given events (oldest first), and sends the frames
  ## the host sends through `sendFrame`.
  TimelineDataSource(label: label, sessionEvents: sessionEvents)

method subscribeFleetFrames*(source: TimelineDataSource;
                             callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] =
  ## Accepted; sends what the host sends through `sendFrame`.
  source.frameSubscribers.subscribe(callback)

proc sendFrame*(source: TimelineDataSource;
                frame: FleetFrame): seq[ProgressDelivery] =
  ## Delivers one fleet frame to every active subscriber. An event frame is
  ## also added to the session's events, so a later `loadSessionEvents`
  ## answers the history after it, as a server's would.
  if frame.kind == ffEvent:
    var found = false
    for entry in source.sessionEvents.mitems:
      if entry[0] == frame.sessionId:
        entry[1].add frame.event
        found = true
    if not found: source.sessionEvents.add (frame.sessionId, @[frame.event])
  source.frameSubscribers.broadcast(success(frame))

method subscribeProgress*(source: SnapshotDataSource;
                          callback: ProgressCallback): ProgressSubscription =
  ## Accepted; sends what the host sends through `sendProgress`, nothing
  ## otherwise.
  source.progressSubscribers.subscribe(callback)

proc sendProgress*(source: SnapshotDataSource;
                   event: ProgressEvent): seq[ProgressDelivery] =
  ## Applies one progress event to the source's own `initiatives` (so a
  ## later `loadInitiatives` answers the state after it, as a server's list
  ## would), then delivers it to every active subscriber, in subscription
  ## order, and returns what it did to each.
  discard source.initiatives.applyProgressEvent(event)
  source.progressSubscribers.broadcast(success(event))
