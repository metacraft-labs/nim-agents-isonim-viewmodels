## `TestRunFeed`: what every surface that shows a change's tests on Agent
## Harbor's platforms reads, and the rules they share -- a helper of the
## viewmodels, as `ActionTracker` is, not a viewmodel of its own. The Tests
## panel (`test_runs_vm.nim`) composes one; so does any other surface that
## offers Run and Record on the same tests. A host that shows two of them
## passes both the same feed and the same tracker, so a press on one is seen
## on the other before the run it asks for exists.
##
## **Reads.** `load` asks the source for the platforms the fleet offers
## (`loadTestPlatforms`), each offered platform's catalog of the change's
## tests (`loadTestCatalog`, the change being the session's), the session's
## test runs (`loadSessionTestRuns`) and, when the scope names a task, the
## task's review record, whose Verification entries are joined with the
## catalog (nim-agents' `joinVerifications`). Each read is an IsoNim async
## value over the seam (`source_loads.nim`): the platforms, the runs and the
## record ask again on each `load`, and the catalogs are a fan-out read for
## each answer of the platforms, so an answer for a replaced load, or one
## that comes after the feed ended, moves nothing, and `state` and `error`
## are derived from the reads. It subscribes to every run not
## finished (`subscribeTestRun`, one `SourceFeed` per run, closed by the
## next load) and folds each event with nim-agents' `applyTestRunEvent`;
## the stream's loss and resumption set `notice`. A reset of the source
## (`subscribeResets`) loads again. The platforms and the runs are what the
## feed cannot do without: a failure of either is the feed's error. A
## catalog read that fails is that platform's: its catalog is `csFailed`
## with the reason, and the read keeps the error (`CatalogRead.error`). A
## catalog the source does not hold for an offered platform (a `missing`
## answer) is not a failure: the read is `missing`, with no tests, so the
## platform keeps its own reasons (no backend serves it, `not discovered`).
## A record that cannot be read leaves the entries unjoined.
##
## **Rules**, one function each, every surface calling the same one:
##
## - `cellsFor(testId)`: one cell per offered platform, in the offer's
##   order, from the newest run that asked for the test on that platform
##   (not run when none did);
## - `runAbsence(testId, platform)`: why Run cannot be pressed there: no
##   backend serves the platform (nim-agents' `runAbsence`), its catalog
##   lacks the test (`not discovered`), a run is already active on it, or a
##   start that covers that test on that platform is still being sent
##   (`Sending…`); "" when it can;
## - `recordAbsence(testId, platform)`: the same, then nim-agents'
##   `recordAbsence` for the test's runner. A Record waits behind a Run of
##   the same test on the same platform that is still being sent (both are
##   starts of one target): it is then not merely disabled but waiting, and
##   says so (`recordWaiting`, `RecordWaitsForRunText`; a provisional
##   decision);
## - `openMode(testId, platform, shiftHeld)`: nim-agents' `openModeOf`; its
##   recording modes start a run, so they are also blocked for every reason
##   `recordAbsence` gives (a run active on the platform, a start being
##   sent).
##
## **Requests.** `runRequest` asks for tests on platforms with the record
## mode and reuse given (the panel's Run: `none`, reuse certified results by
## default); `recordRequest` asks to record them, `record=all`,
## `reuse=never`, since a recorded request never reuses. `submit` sends a
## request through the shared tracker; once the source confirms a start the
## feed reads the session's runs again and subscribes to the new one.
## `cancelRequest` cancels a run.
##
## The feed holds no presentation state: what the reader sets (the
## platforms switched on, filters, open rows) is each surface's.
##
## **Reacting to the data.** A surface that acts when the data changes does
## so with an effect over `generation` (tracked) made under its own owner,
## so the reaction ends with the surface. The feed keeps no list of its
## readers; the deprecated `listen` is such an effect in a root of its own.
##
## **Lifetime.** The feed owns what it reads in a reactive root of its own,
## made by `newTestRunFeed` under the owner current then (when there is
## one). `close` ends that root, and so does the owner's disposal: every
## read still out, the catalogs' fan-out, the derived `state` and `error`,
## the subscriptions and the deprecated listeners. An answer that comes
## after moves nothing, and `load` asks nothing more; the data held at the
## end stays readable. A feed made with no owner lives until its `close`,
## so whoever makes it that way closes it.
##
## **Cost of a read.** A panel lists hundreds of tests on several platforms
## and asks these rules once per cell, so a read between two changes of the
## data must not redo the catalog's merge. The merged catalog (`tests`), its
## test-id index (`testOf`) and each platform's set of test ids (the `not
## discovered` rule) are built once per `generation` and reused until the
## data changes again.

import std/[sets, strutils, tables]
import isonim/core/[signals, computation]
from isonim/core/batch import untrack
from isonim/core/owner import createRoot, getOwner, onCleanup, runWithOwner
from isonim/core/graph import OwnerBase
import isonim/viewmodel
import nim_agents/agent_harbor/[operator_actions, review_record]
import nim_agents/agent_harbor/test_runs
import ./data_source
import ./action_tracker
import ./source_feed
import ./source_loads
import ./trace_placement

const
  SendingText* = "Sending\xE2\x80\xA6"
    ## A press whose action the source has not answered yet.
  RecordWaitsForRunText* = "Waiting for the Run on this platform, which is being sent"
    ## Record on a cell whose Run is still being sent: it waits behind it.
  StreamLostPrefix* = "Lost the run's events; reconnecting\xE2\x80\xA6"
  DiscoveringPrefix* = "Discovering tests on "
  NotStartedPrefix* = "Not started: "
    ## A start the source refused: what follows is its reason.
  RecordingWord* = "recording\xE2\x80\xA6"
    ## A cell whose test is being recorded.

type
  CatalogRead* = object
    ## One offered platform's catalog as the feed holds it.
    platform*: TestPlatform
    loaded*: bool                 ## the source answered
    catalog*: PlatformCatalog
      ## The answer; after a failed read, `csFailed` with the error as its
      ## reason.
    error*: string                ## the read failed: why ("" otherwise)
    missing*: bool
      ## The source holds no catalog for the platform (`DataResult.missing`):
      ## not a failure; the platform has no tests listed.
    missingReason*: string        ## the source's words for a `missing` answer

  FeedListener* = proc() {.closure.}

  OpenOutcome* = enum
    ## What became of an open that started a recorded run (`openOutcome`).
    ooWaiting = "waiting"      ## no new trace yet: keep waiting
    ooCreated = "created"      ## the new trace exists: open it
    ooDiscarded = "discarded"  ## the recording was not kept: stop waiting

  TestRunFeed* = ref object
    source: AgentHarborDataSource
    scope*: ReviewScope
    tracker: ActionTracker
    loaded: Signal[bool]
      ## `load` was called: the question of the platforms, the runs and the
      ## record (each `load` after the first asks them again).
    platformLoad: AsyncValue[seq[PlatformOffer]]
    runLoad: AsyncValue[seq[TestRunState]]
    recordLoad: AsyncValue[TaskReview]
    platformsAnswer: Signal[SourceAnswer[seq[PlatformOffer]]]
      ## The platforms' answer the catalogs are read for (nil while a load
      ## is out): the question of `catalogLoad`.
    catalogLoad: AsyncValue[seq[FanOutChunk[DataResult[PlatformCatalog]]]]
      ## Each chunk's value is the source's answer when it found the
      ## catalog or answered `missing`; only a failed read is a failed
      ## chunk (the fan-out keeps no `missing` of its own).
    offers: seq[PlatformOffer]
    catalogs: seq[CatalogRead]
    runs: seq[TestRunState]
    verifications: seq[VerificationEntry]
    runFeeds: seq[(string, SourceFeed[TestRunUpdate])]
      ## One per run followed; closed by the next `load` and by `close`.
    resets: SourceFeed[StreamReset]
    lost: seq[(string, string)]   ## run id, reason: streams lost and not resumed
    listenRoots: Table[int, proc()]
      ## The deprecated `listen`'s roots, by id, as their disposals; made
      ## under `root`, so they end with it.
    nextListener: int
    root: OwnerBase
      ## The feed's own reactive root: its reads, its memos and the
      ## deprecated listeners live in it.
    endRoot: proc()
      ## Disposes `root`: what `close` calls.
    ended: bool
      ## `root` was disposed, by `close` or with the owner it was made
      ## under: nothing loads any more.
    revision*: Signal[int]
      ## Moves whenever the data changes.
    readiness*: ReadinessMarks
      ## Per `load`, when each read first shows its answer: `test-platforms`,
      ## `test-runs`, `test-catalogs` (first: the first platform's catalog;
      ## complete: every offered platform's) and, for a scope naming a task,
      ## `test-record`. A failed read marks nothing; a `missing` catalog is
      ## an answer and marks as one.
    state*: Memo[AsyncState]
      ## `asLoading` until the platforms and the runs have answered, then
      ## `asReady`; `asError` when either read failed (derived from the
      ## loads).
    error*: Memo[string]
    generation: int
      ## Moves with every change of the data, including the clearing a
      ## `load` does before any answer (which does not move `revision`):
      ## what the memoized reads below are keyed on.
    memoGeneration: int           ## the generation the memo was built at; -1: none
    memoTests: seq[CatalogTest]   ## `mergeCatalogs` of the held catalogs
    memoIndex: Table[string, int] ## test id -> its index in `memoTests`
    memoListed: Table[string, HashSet[string]]
      ## platform key -> the test ids its discovered catalog holds

proc changed(feed: TestRunFeed)
proc foldOffers(feed: TestRunFeed; offers: seq[PlatformOffer])
proc foldCatalog(feed: TestRunFeed; chunk: FanOutChunk[DataResult[PlatformCatalog]])
proc foldRuns(feed: TestRunFeed; runs: seq[TestRunState])
proc foldRecord(feed: TestRunFeed; review: TaskReview)
proc closeSubscriptions(feed: TestRunFeed)
proc buildReads(f: TestRunFeed)

proc newTestRunFeed*(source: AgentHarborDataSource; scope: ReviewScope;
                     tracker: ActionTracker = nil): TestRunFeed =
  ## A feed of the tests of `scope`'s change (its session; its task's plan
  ## for the Verification join, when it names one) over `source`; nothing
  ## loads until `load`.
  ##
  ## The feed makes a reactive root of its own, under the current owner
  ## when there is one (the surface's viewmodel that makes it, or the
  ## host's root for a feed shared by several surfaces), and builds its
  ## reads in it. `close` ends the root, and so does that owner's
  ## disposal: an answer that comes after moves nothing. Made with no
  ## current owner, the feed lives until `close`, which its maker calls.
  let f = TestRunFeed(source: source, scope: scope,
              tracker: (if tracker.isNil: newActionTracker() else: tracker),
              loaded: createSignal(false),
              platformsAnswer: createSignal(SourceAnswer[seq[PlatformOffer]](nil)),
              resets: newSourceFeed[StreamReset](),
              readiness: newReadinessMarks("agent-harbor:"),
              revision: createSignal(0), memoGeneration: -1)
  createRoot proc(dispose: proc()) =
    f.root = getOwner()
    f.endRoot = dispose
    # Runs once the root's children (the reads, the memos, the listeners)
    # are disposed, whoever ends it: `close` or the owner.
    onCleanup proc() =
      f.ended = true
      f.closeSubscriptions()
      f.listenRoots.clear()
    f.buildReads()
  f

proc buildReads(f: TestRunFeed) =
  ## The feed's async values and derived state, made under its root.
  let loaded = f.loaded
  proc asked(): Option[bool] =
    if loaded.val: some(true) else: none(bool)
  f.platformLoad = createSourceLoad[bool, seq[PlatformOffer]](asked,
    proc(_: bool; done: TestPlatformsCallback) = f.source.loadTestPlatforms(done),
    proc(_: bool; offers: seq[PlatformOffer]) = f.foldOffers(offers),
    f.readiness, "test-platforms")
  f.runLoad = createSourceLoad[bool, seq[TestRunState]](asked,
    proc(_: bool; done: SessionTestRunsCallback) =
      f.source.loadSessionTestRuns(f.scope.sessionId, done),
    proc(_: bool; runs: seq[TestRunState]) = f.foldRuns(runs),
    f.readiness, "test-runs")
  f.recordLoad = createSourceLoad[bool, TaskReview](
    proc(): Option[bool] =
      # Only a scope naming a task has a record to join.
      if f.scope.taskId.len > 0: asked() else: none(bool),
    proc(_: bool; done: ReviewCallback) = f.source.loadReviewRecord(f.scope, done),
    proc(_: bool; review: TaskReview) = f.foldRecord(review),
    f.readiness, "test-record")
  # One catalog per offered platform, read for each answer of the platforms
  # (a fan-out chained on it): a reload withdraws the answer, so a catalog
  # still out for the previous one folds nothing.
  let platformsAnswer = f.platformsAnswer
  # A found or `missing` answer is passed on whole, as `createSourceLookup`
  # does, so a `missing` catalog is not folded as a failed read.
  f.catalogLoad = createChainedFanOut[seq[PlatformOffer], PlatformOffer,
                                      DataResult[PlatformCatalog]](
    proc(): SourceAnswer[seq[PlatformOffer]] = platformsAnswer.val,
    proc(offers: seq[PlatformOffer]): seq[PlatformOffer] = offers,
    proc(_: seq[PlatformOffer]; offer: PlatformOffer;
         done: proc(answer: DataResult[DataResult[PlatformCatalog]]) {.closure.}) =
      f.source.loadTestCatalog(f.scope.sessionId, offer.platform.features,
        proc(answer: DataResult[PlatformCatalog]) =
          if answer.ok or answer.missing: done(success(answer))
          else: done(failure[DataResult[PlatformCatalog]](answer.error))),
    proc(_: seq[PlatformOffer]; chunk: FanOutChunk[DataResult[PlatformCatalog]]) =
      f.foldCatalog(chunk),
    marks = f.readiness, element = "test-catalogs")
  let platformLoad = f.platformLoad
  let runLoad = f.runLoad
  f.state = createMemo(proc(): AsyncState =
    let platforms = asyncStateOf(platformLoad.status)
    let runs = asyncStateOf(runLoad.status)
    if platforms == asError or runs == asError: asError
    elif platforms == asReady and runs == asReady: asReady
    elif platforms == asIdle: asIdle
    else: asLoading)
  f.error = createMemo(proc(): string =
    if platformLoad.error.len > 0: platformLoad.error else: runLoad.error)

proc tracker*(feed: TestRunFeed): ActionTracker = feed.tracker
proc source*(feed: TestRunFeed): AgentHarborDataSource = feed.source

proc listen*(feed: TestRunFeed; listener: FeedListener): int {.deprecated:
    "make an effect over the feed's `generation` under your own owner".} =
  ## Calls `listener` after each write or batch that changed the feed's
  ## data (once for all the changes it made, when it has ended), never on
  ## registering; returns the id `unlisten` takes.
  ##
  ## Deprecated: a reader of the feed reacts to its data with an effect of
  ## its own over `generation`, which ends with the reader's owner. This is
  ## that effect, in a root under the feed's own: it lives until `unlisten`
  ## or until the feed ends, whatever owner was current when it was
  ## registered. After the feed ended (its data no longer changes) it
  ## registers nothing, and `unlisten` ignores the id.
  inc feed.nextListener
  let id = feed.nextListener
  if feed.ended: return id
  let f = feed
  runWithOwner(feed.root, proc() =
    createRoot proc(dispose: proc()) =
      f.listenRoots[id] = dispose
      var first = true
      createEffect proc() =
        # Tracked: `revision` moves exactly when the data changes.
        discard f.revision.val
        if first:
          first = false
        else:
          untrack(listener))
  id

proc unlisten*(feed: TestRunFeed; id: int) {.deprecated:
    "make an effect over the feed's `generation` under your own owner".} =
  ## Ends the listener `id`; nothing for an id that is not listening.
  var dispose: proc()
  if feed.listenRoots.pop(id, dispose): dispose()

proc changed(feed: TestRunFeed) =
  ## The data changed: every reader of `revision` (the memoized reads, the
  ## surfaces' effects) runs again once the write or the batch has ended.
  inc feed.generation
  feed.revision.val = feed.revision.val + 1

# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

proc runIndex(feed: TestRunFeed; id: string): int =
  for i, run in feed.runs:
    if run.id == id: return i
  -1

proc subscribed(feed: TestRunFeed; id: string): bool =
  for (runId, f) in feed.runFeeds:
    if runId == id and f.subscribed: return true
  false

proc setLost(feed: TestRunFeed; id, reason: string) =
  var kept: seq[(string, string)]
  for (r, why) in feed.lost:
    if r != id: kept.add (r, why)
  if reason.len > 0: kept.add (id, reason)
  feed.lost = kept

proc follow(feed: TestRunFeed; id: string) =
  ## Subscribes to the run's events, once. The subscription is a feed of
  ## the source's pushes (`SourceFeed`), closed by the next `load` and by
  ## `close`: an event a source delivers after that moves nothing.
  if feed.subscribed(id): return
  let f = feed
  let events = newSourceFeed[TestRunUpdate]()
  feed.runFeeds.add (id, events)
  events.open(
    proc(callback: FeedCallback[TestRunUpdate]): Subscription[TestRunUpdate] =
      f.source.subscribeTestRun(id, callback),
    proc(u: TestRunUpdate): bool =
      case u.kind
      of truLost:
        f.setLost(id, (if u.reason.len > 0: u.reason else: "the stream closed"))
        f.changed()
        true
      of truResumed:
        f.setLost(id, "")
        f.changed()
        true
      of truEvent:
        let i = f.runIndex(id)
        if i < 0: return false
        var event = u.event
        if event.testRunId.len == 0: event.testRunId = id
        if f.runs[i].applyTestRunEvent(event):
          f.changed()
          true
        else: false)

proc closeRunFeeds(feed: TestRunFeed) =
  for (_, events) in feed.runFeeds: events.close()
  feed.runFeeds = @[]

proc foldOffers(feed: TestRunFeed; offers: seq[PlatformOffer]) =
  ## The platforms' answer: one catalog read per offered platform, not
  ## answered yet, each read for this answer (`catalogLoad`).
  feed.offers = offers
  feed.catalogs = @[]
  for offer in offers:
    feed.catalogs.add CatalogRead(platform: offer.platform)
  feed.platformsAnswer.val = answerOf(offers)
  feed.changed()

proc foldCatalog(feed: TestRunFeed; chunk: FanOutChunk[DataResult[PlatformCatalog]]) =
  ## One offered platform's catalog read, answered (its index is the
  ## offer's, and `catalogs` was built from the same answer): the catalog;
  ## `missing`, not a failure; or a failed read, `csFailed` with the reason.
  let at = chunk.index
  feed.catalogs[at].loaded = true
  case chunk.outcome.kind
  of OutcomeKind.answered:
    let answer = chunk.outcome.value
    if answer.ok:
      feed.catalogs[at].catalog = answer.value
      # The catalog is the offered platform's, whatever the answer spells
      # its platform as.
      feed.catalogs[at].catalog.platform = feed.catalogs[at].platform
    else:
      feed.catalogs[at].missing = true
      feed.catalogs[at].missingReason = answer.error
      feed.catalogs[at].catalog = PlatformCatalog(platform: feed.catalogs[at].platform,
                                                  state: csDiscovered)
  else:
    let error = chunk.outcome.error
    feed.catalogs[at].error = error
    feed.catalogs[at].catalog = PlatformCatalog(platform: feed.catalogs[at].platform,
                                                state: csFailed, reason: error)
  feed.changed()

proc foldRuns(feed: TestRunFeed; runs: seq[TestRunState]) =
  ## The session's runs; a subscription to each one not finished.
  feed.runs = runs
  for run in feed.runs:
    if run.isActive: feed.follow(run.id)
  feed.changed()

proc foldRecord(feed: TestRunFeed; review: TaskReview) =
  ## The task's Verification entries, each with its milestone.
  feed.verifications = @[]
  for m in review.record.milestones:
    for v in m.verifications:
      var entry = v
      if entry.milestoneId.len == 0: entry.milestoneId = m.id
      feed.verifications.add entry
  feed.changed()

proc closeSubscriptions(feed: TestRunFeed) =
  feed.closeRunFeeds()
  feed.resets.close()

proc close*(feed: TestRunFeed) =
  ## Ends the feed: disposes its root (every read still out, whose answer
  ## then moves nothing; the catalogs' fan-out; `state` and `error`, which
  ## keep their values; the deprecated listeners) and cancels every
  ## subscription. The data held stays readable; `load` asks nothing more.
  ## What the disposal of a surface that made the feed does, and what the
  ## owner the feed was made under does when it ends. Idempotent.
  if not feed.ended: feed.endRoot()

proc restart*(feed: TestRunFeed)

proc load*(feed: TestRunFeed) =
  ## Reads the platforms, their catalogs, the runs and the record; `asLoading`
  ## until the platforms and the runs have answered. A load while one is out
  ## replaces it: an answer for the earlier one moves nothing. Starts the
  ## readiness marks again. Does nothing once the feed has ended (`close`):
  ## it asks nothing and clears nothing.
  if feed.ended: return
  feed.readiness.beginLoad()
  feed.closeRunFeeds()
  feed.offers = @[]
  feed.catalogs = @[]
  feed.runs = @[]
  feed.verifications = @[]
  feed.lost = @[]
  # The data was just cleared: nothing memoized before this may be read.
  inc feed.generation
  # The platforms' answer is withdrawn until this load's: a catalog still
  # out for it now folds nothing.
  feed.platformsAnswer.val = nil
  let f = feed
  if not feed.resets.subscribed:
    feed.resets.openResets(feed.source, proc(reset: StreamReset): bool =
      f.restart()
      true)
  if untrack(proc(): bool = feed.loaded.val):
    feed.platformLoad.refresh(pending = true)
    feed.runLoad.refresh(pending = true)
    feed.recordLoad.refresh(pending = true)
  else:
    feed.loaded.val = true

proc restart*(feed: TestRunFeed) =
  ## Loads again, as after a source's reset.
  feed.load()

proc refreshRuns*(feed: TestRunFeed) =
  ## Reads the session's runs again (after a confirmed start), keeping the
  ## rest and the state shown; subscribes to every run not finished.
  ## Nothing once the feed has ended.
  if feed.ended: return
  feed.runLoad.refresh()

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

proc generation*(feed: TestRunFeed): int =
  ## Tracked: a number that moves with every change of the feed's data and
  ## only then; a surface keys what it builds from the feed on it.
  discard feed.revision.val
  feed.generation

proc memoize(feed: TestRunFeed) =
  ## Builds the merged catalog, its index and each platform's listed ids,
  ## unless they were already built at this generation.
  if feed.memoGeneration == feed.generation: return
  var held: seq[PlatformCatalog]
  var seen = initHashSet[string]()
  feed.memoListed = initTable[string, HashSet[string]]()
  for c in feed.catalogs:
    let usable = c.loaded and c.error.len == 0 and not c.missing
    if usable: held.add c.catalog
    # A platform's rule reads its first catalog, as `catalogOf` does.
    let key = platformKey(c.platform)
    if seen.containsOrIncl(key): continue
    if usable and c.catalog.state == csDiscovered:
      var ids = initHashSet[string]()
      for t in c.catalog.tests: ids.incl t.id
      feed.memoListed[key] = ids
  feed.memoTests = mergeCatalogs(held)
  feed.memoIndex = initTable[string, int]()
  for i, t in feed.memoTests: feed.memoIndex[t.id] = i
  feed.memoGeneration = feed.generation

proc offers*(feed: TestRunFeed): seq[PlatformOffer] =
  ## Tracked: the platforms the fleet offers, in its order.
  discard feed.revision.val
  feed.offers

proc catalogs*(feed: TestRunFeed): seq[CatalogRead] =
  ## Tracked: each offered platform's catalog read, in the offer's order.
  discard feed.revision.val
  feed.catalogs

proc runs*(feed: TestRunFeed): seq[TestRunState] =
  ## Tracked: the session's runs, oldest first.
  discard feed.revision.val
  feed.runs

proc run*(feed: TestRunFeed; id: string): TestRunState =
  ## Tracked: the run `id` (an empty state when the feed holds none).
  discard feed.revision.val
  let i = feed.runIndex(id)
  if i >= 0: feed.runs[i] else: TestRunState()

proc latestRun*(feed: TestRunFeed): TestRunState =
  ## Tracked: the newest run (an empty state when there is none).
  discard feed.revision.val
  if feed.runs.len > 0: feed.runs[^1] else: TestRunState()

proc offerOf*(feed: TestRunFeed; platform: string): PlatformOffer =
  ## The offer of the platform key `platform` (an empty offer when the fleet
  ## does not offer it).
  for offer in feed.offers:
    if platformKey(offer.platform) == platform: return offer
  PlatformOffer(platform: testPlatform(platform.split('+')))

proc catalogOf*(feed: TestRunFeed; platform: string): CatalogRead =
  for c in feed.catalogs:
    if platformKey(c.platform) == platform: return c
  CatalogRead(platform: testPlatform(platform.split('+')))

proc tests*(feed: TestRunFeed): seq[CatalogTest] =
  ## Tracked: every test any platform's catalog holds, once, in the order
  ## first seen (the offer's order, then each catalog's), with the platforms
  ## that hold it.
  ## Built once per generation.
  discard feed.revision.val
  feed.memoize()
  feed.memoTests

proc testOf*(feed: TestRunFeed; testId: string): CatalogTest =
  ## Tracked: the merged catalog's test `testId` (one with only its id and
  ## runner when no catalog holds it); a lookup.
  discard feed.revision.val
  feed.memoize()
  let i = feed.memoIndex.getOrDefault(testId, -1)
  if i >= 0: feed.memoTests[i] else: CatalogTest(id: testId, runner: runnerOf(testId))

proc joined*(feed: TestRunFeed): seq[JoinedVerification] =
  ## Tracked: the plan's Verification entries, each with the catalog test it
  ## names (`joinVerifications`), in the plan's order.
  discard feed.revision.val
  joinVerifications(feed.tests, feed.verifications)

proc joined*(feed: TestRunFeed; entry: VerificationEntry): JoinedVerification =
  ## The join's answer for one entry.
  joinVerifications(feed.tests, [entry])[0]

proc cellsFor*(feed: TestRunFeed; testId: string): seq[TestCell] =
  ## Tracked: one cell per offered platform, in the offer's order: the cell
  ## of the newest run that asked for the test on that platform, or not run.
  discard feed.revision.val
  for offer in feed.offers:
    let key = platformKey(offer.platform)
    var found = false
    for i in countdown(feed.runs.high, 0):
      if feed.runs[i].hasCell(key, testId):
        result.add feed.runs[i].cell(key, testId)
        found = true
        break
    if not found:
      result.add TestCell(testId: testId, platform: key, status: tsNotRun)

proc cellOf*(feed: TestRunFeed; testId, platform: string): TestCell =
  ## Tracked: the cell of `testId` on the platform key `platform`.
  for c in feed.cellsFor(testId):
    if c.platform == platform: return c
  TestCell(testId: testId, platform: platform, status: tsNotRun)

proc activeOn*(feed: TestRunFeed; platform: string): bool =
  ## Tracked: whether a run of the session is active on the platform.
  discard feed.revision.val
  for run in feed.runs:
    for p in run.platformRuns:
      if platformKey(p.platform) == platform and p.isActive: return true
  false

proc sending*(feed: TestRunFeed; testId, platform: string): bool =
  ## Tracked: whether a start that covers `testId` on `platform` is still
  ## being sent, from any surface over the same tracker.
  for entry in feed.tracker.submitting:
    let a = entry.action
    if a.kind != oaStartTestRun: continue
    if testId notin a.choices: continue
    for (key, value) in a.params:
      if key == "platform" and platformKey(value.split('+')) == platform: return true
  false

proc runSending*(feed: TestRunFeed; testId, platform: string): bool =
  ## Tracked: whether a Run (a start that records nothing) covering `testId`
  ## on `platform` is still being sent.
  for entry in feed.tracker.submitting:
    let a = entry.action
    if a.kind != oaStartTestRun or testId notin a.choices: continue
    var records = false
    for (key, value) in a.params:
      if key == "record" and value != $rmNone: records = true
    if records: continue
    for (key, value) in a.params:
      if key == "platform" and platformKey(value.split('+')) == platform: return true
  false

proc sendingOn*(feed: TestRunFeed; platform: string): bool =
  ## Tracked: whether any start naming `platform` is still being sent.
  for entry in feed.tracker.submitting:
    let a = entry.action
    if a.kind != oaStartTestRun: continue
    for (key, value) in a.params:
      if key == "platform" and platformKey(value.split('+')) == platform: return true
  false

proc notice*(feed: TestRunFeed): string =
  ## Tracked: `Lost the run's events; reconnecting…` while a run's stream is
  ## lost; "" otherwise.
  discard feed.revision.val
  if feed.lost.len > 0: StreamLostPrefix else: ""

proc lostReason*(feed: TestRunFeed): string =
  discard feed.revision.val
  if feed.lost.len > 0: feed.lost[0][1] else: ""

proc catalogAbsence(feed: TestRunFeed; testId, platform: string): string =
  ## `not discovered` unless the platform's catalog was read, discovered,
  ## and holds the test.
  feed.memoize()
  if platform in feed.memoListed and testId in feed.memoListed[platform]: ""
  else: NotDiscoveredText

proc runAbsence*(feed: TestRunFeed; testId, platform: string): string =
  ## Tracked: why Run cannot be pressed for `testId` on `platform`; "" when
  ## it can (see the module comment).
  discard feed.revision.val
  let served = runAbsence(feed.offers, platform.split('+'))
  if served.len > 0: return served
  let listed = feed.catalogAbsence(testId, platform)
  if listed.len > 0: return listed
  if feed.activeOn(platform): return RunInProgressOnPlatformText
  if feed.sending(testId, platform): return SendingText
  ""

proc recordAbsence*(feed: TestRunFeed; testId, platform: string): string =
  ## Tracked: why Record cannot be pressed for `testId` on `platform`; the
  ## run's reasons first, then the platform's recorders for the test's
  ## runner.
  let run = feed.runAbsence(testId, platform)
  if run == SendingText and feed.runSending(testId, platform): return RecordWaitsForRunText
  if run.len > 0: return run
  recordAbsence(feed.offerOf(platform), feed.testOf(testId).runner)

proc recordWaiting*(feed: TestRunFeed; testId, platform: string): bool =
  ## Tracked: whether Record on the cell waits behind its Run, still being
  ## sent (its words: `RecordWaitsForRunText`).
  feed.recordAbsence(testId, platform) == RecordWaitsForRunText

proc openMode*(feed: TestRunFeed; testId, platform: string; shiftHeld: bool): OpenMode =
  ## Tracked: what the open control does on the cell now (`openModeOf`); its
  ## recording modes are also blocked while a start covering the cell is
  ## being sent.
  let cell = feed.cellOf(testId, platform)
  var offerCell = cell
  if offerCell.runner.len == 0: offerCell.runner = feed.testOf(testId).runner
  result = openModeOf(offerCell, feed.offerOf(platform), shiftHeld)
  if result.kind != omOpenExisting and result.absence.len == 0:
    # A recording mode starts a run: the platform's reasons not to start
    # one (a run active there, a start still sending, …) are its too.
    result.absence = feed.recordAbsence(testId, platform)

proc platformLabelOf*(feed: TestRunFeed; platform: string): string =
  ## The label of the platform key `platform` (`Linux x86-64`): the offer's,
  ## else the one its features spell.
  let offer = feed.offerOf(platform)
  if offer.platform.label.len > 0: offer.platform.label else: platformLabel(platform.split('+'))

proc cellDurationText*(cell: TestCell): string =
  ## `12 ms`, `1.2 s`; "" for a cell with no duration and for a reused
  ## result (it did not run).
  if not cell.hasDuration or cell.reused: ""
  elif cell.durationMs >= 1000: $(cell.durationMs div 1000) & "." &
    $((cell.durationMs mod 1000) div 100) & " s"
  else: $cell.durationMs & " ms"

proc openTitle*(feed: TestRunFeed; testId, platform: string; shiftHeld: bool;
                placement: PlacementContext): string =
  ## Tracked: the open control's title (L11): what it does, why it cannot,
  ## and where the trace opens (the placement sentence). Every surface's.
  let mode = feed.openMode(testId, platform, shiftHeld)
  let head = case mode.kind
    of omOpenExisting: "Open the recorded trace. "
    of omRefreshAndOpen: "Record again, then open the new trace. "
    of omRecordAndOpen: "Record, then open the trace. "
  if mode.absence.len > 0: return head & mode.absence
  head & placement.placementSentence(false)

proc openOutcome*(feed: TestRunFeed; testId, platform, traceBefore: string): OpenOutcome =
  ## Tracked: what became of an open that started a recorded run of
  ## `testId` on `platform` when the cell's trace was `traceBefore`: a new
  ## trace is created, the recording was not kept, or neither yet.
  let cell = feed.cellOf(testId, platform)
  if cell.recording == recRecorded and cell.trace.len > 0 and cell.trace != traceBefore:
    ooCreated
  elif cell.recording == recDiscarded: ooDiscarded
  else: ooWaiting

# ---------------------------------------------------------------------------
# Requests
# ---------------------------------------------------------------------------

proc startRequest*(feed: TestRunFeed; tests, platforms: openArray[string];
                   record: RecordMode; reuse: ReusePolicy): OperatorAction =
  ## A start of `tests` on the platform keys `platforms` with the record mode
  ## and reuse given.
  startTestRun(feed.scope.sessionId, @tests, @platforms, $record,
               (if record != rmNone: $rpNever else: $reuse))

proc runRequest*(feed: TestRunFeed; tests, platforms: openArray[string];
                 reuse = rpCertified; record = rmNone): OperatorAction =
  ## The panel's Run: no recording unless `record` asks for one, and reuse
  ## as given (certified results by default). A request that records never
  ## reuses.
  feed.startRequest(tests, platforms, record, reuse)

proc recordRequest*(feed: TestRunFeed; tests, platforms: openArray[string]): OperatorAction =
  ## Record: `record=all`, `reuse=never` (a recorded request never reuses).
  feed.startRequest(tests, platforms, rmAll, rpNever)

proc cancelRequest*(feed: TestRunFeed; runId: string): OperatorAction =
  cancelTestRun(runId, feed.scope.sessionId)

proc submit*(feed: TestRunFeed; action: OperatorAction;
             done: proc(entry: TrackedAction) {.closure.} = nil): bool =
  ## Sends `action` through the shared tracker. False, and nothing is sent,
  ## while the same request is still being sent. A confirmed start or
  ## cancel makes the feed read the session's runs again. After the feed
  ## ended (`close`) the action is still sent, since the tracker is the
  ## host's and other surfaces may share it, but its confirmation reads
  ## nothing.
  let f = feed
  feed.tracker.submit(feed.source, action, proc(entry: TrackedAction) =
    if entry.status == astConfirmed and
        entry.action.kind in {oaStartTestRun, oaCancelTestRun}:
      f.refreshRuns()
    if not done.isNil: done(entry))

proc platformsOf*(action: OperatorAction): seq[string] =
  ## The platform keys a start names.
  for (key, value) in action.params:
    if key == "platform": result.add platformKey(value.split('+'))

proc distinctTests*(tests: openArray[CatalogTest]): seq[string] =
  ## The ids, once each, in order.
  var seen = initHashSet[string]()
  for t in tests:
    if not seen.containsOrIncl(t.id): result.add t.id
