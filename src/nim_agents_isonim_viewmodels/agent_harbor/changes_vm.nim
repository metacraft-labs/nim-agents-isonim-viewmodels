## `ChangesVM`: one change in four tabs, in the order a reviewer reads it --
## a REVIEW TABS pattern: Spec Changes, Tests, Implementation Details and
## Code, under one panel titled `Changes`.
##
## The domain is nim-agents' `review_record` (the plan's review record, the
## approval grammar, the tiers, the tabs and their order) and `change_diff`
## (the change's files, their origins, key files first, filters). This
## viewmodel publishes them for one task's plan and one session's diff:
##
## - **what the data puts in** -- the load state, the error, the review
##   record and its open approval requests, the diff's file list, each
##   file's loaded hunks -- is cleared on `restart`;
## - **what the reader sets** -- the active tab (set once, on the first
##   load, to the first tab with content, then the reader's), the milestone
##   in scope, the open cards and which of them shows its diff, the Code
##   tab's filter, search, base and selected file, the open Request Changes
##   input and its text, the card whose revert waits for confirmation -- is
##   kept on `restart` where it still exists.
##
## **Loading.** `load` asks for the record (`loadReviewRecord`) and the
## diff's file list (`loadChangeDiff`) together, then, for each answer of
## the diff, the hunks of the changed spec and governance files
## (`loadFileDiff`, a fan-out), which tiers 1 and 2 are read from; it is
## ready when all have answered. A changed line's requirement is decided in
## its spec file read whole, so each changed spec file is also read whole
## after the change (`loadFileContent`, pinned to the diff's `snapshot`, the
## files its hunks' new line numbers count in), and the file before the
## change is that file with its hunks undone, when they apply exactly
## (`undoHunks`). The panel is ready, and the tiers are drawn once, when
## those reads have answered too (`specReadsPending`): a card is never drawn
## and then renamed. A diff that names no snapshot asks no read, and a read
## that fails, is missing or is not supported answers at once: either way
## that file is unread, and its changed lines go to its card whose
## requirement is unknown. Each read is an IsoNim async value over the
## seam (`source_loads.nim`), so an answer for a replaced load, or one that
## comes after the panel was disposed, moves nothing, and `state` and
## `error` are derived from them. A failed record read is the panel's
## error; a failed diff read leaves the record readable, and the Code tab
## says why it has no diff. A task with no plan (`TaskReview.hasPlan` false,
## or a record the source does not hold) shows only Spec Changes, read from
## the diff, and Code. A plan the source cannot serve (`hasPlan` false with
## parts `unavailable`) shows all four tabs; Tests and Implementation Details
## show no count and say the part is not available. A diff whose read failed
## says so in Code (`Could not read the session's changes`), one whose route
## the server does not have says it is not available, and a session the
## server does not know is the panel's error (`Session not found`), one the
## server was still capturing after its last read says `Agent Harbor did not
## finish capturing this session's changes`, and a diff the source does not
## hold still says `No diff data`. A file whose hunks cannot be shown says
## why where they would be: not available, `Could not read <file>`, or the
## source's own reason for a file it does not hold. When the source read
## the session's branch (`TaskReview.changes`), the panel shows its header
## (`branchHeader`) and Code shows two ranges: the session diff's files,
## then the paths committed on the branch that the diff does not touch, each
## row marked where it stands (`FileRow.mark`); a branch with nothing to
## show says why (`branchNotice`). A file's hunks load when the reader opens it
## (`loadFile`), each file with its own state (`FileDiffState`): those
## loads are a cache by path that the reader fills in any order and that
## outlives the selection, which no one async value's question models, so
## they stay per-file states, each load asked for the diff's answer shown.
##
## **Actions.** The reader's (`selectTab`, `selectMilestone`, `toggleCard`,
## `toggleDiff`, `setFilter`, `setQuery`, `selectBase`, `selectFile`,
## `stepFile`, `openInEditor`) move only this viewmodel; `openInEditor`
## publishes the path a host opens as a unified-diff editor tab. The writes
## (`approve`, `submitRequestChanges`, `confirmRevert`, `applyStaged`,
## `discardStaged`) go through the shared `ActionTracker` to the source's
## `submitAction`; a confirmed one reloads the record, as a server's change
## reaches a reader.
##
## **Undo / Revert asks first.** Reverting a spec change undoes what the
## task wrote to the plan, so the press only asks: `requestRevert` marks the
## card as waiting for the reader's confirmation (`revertCard`, the card's
## `confirmingRevert`) and sends nothing; `confirmRevert` sends the revert,
## `cancelRevert` drops the question. One card waits at a time, and a
## confirmation whose card is no longer listed sends nothing.
##
## Narrow tab labels come from the domain (`tabLabel`), so every host
## shortens them alike; widths stay in the hosts.
##
## **The Tests tab's runs per platform** (CTF-P4 step 7a). Each Verification
## entry the catalog knows gets one cell per platform the fleet offers, from
## the session's test runs, and its row opens on one sub-row per platform
## with Run, Record and the open control. The data and every rule (why a
## cell cannot be run or recorded, what its open control does, its title)
## are a `TestRunFeed`'s, never restated here; the Tests panel calls the same
## ones. A host that shows both passes them the same feed and tracker, so a
## press in one is seen in the other before its run exists. With no feed
## given the panel makes one over its source for its scope, and it ends
## with the panel. A feed that cannot be read leaves the tab as it was and
## says so once (`testsNotice`, `retryTestRuns`). Cancel, the platforms
## switched on, the record mode and reuse stay in the Tests panel, which
## the entry's link asks the host to show (`testsRequest`): with the entry's
## catalog test selected (`openInTests`), or, where no catalog that answered
## names the test, with nothing selected (`showTestsPanel`): an entry the
## catalog does not know, a platforms read or every catalog read that
## failed, and the catalogs still loading. The link does not wait for the
## catalogs: while they load it shows the panel with nothing selected, and
## once the catalog answers the same link selects the test. `testsLink` says
## which, and a view titles the show-panel link `ShowTestsPanelTitle`. The
## two are distinct kinds of `TestsRequest`: an empty test id never stands
## for "show the panel". The tab imports neither the Tests
## panel's viewmodel nor the trace opener's: a trace to open is published
## (`requestedTrace`) for the host to hand to its trace opener.

import std/[options, sets, strutils]
import isonim/core/[signals, owner, computation]
from isonim/core/batch import batch, untrack
import isonim/viewmodel
import nim_agents/agent_harbor/operator_actions
import nim_agents/agent_harbor/test_runs
import ./data_source
import ./action_tracker
import ./source_loads
import ./test_run_feed
import ./trace_placement

export data_source, action_tracker, viewmodel, signals, test_run_feed, trace_placement

const
  ChangesPanelTitle* = "Changes"
  ChangesLoadingNotice* = "Loading changes\xE2\x80\xA6"
  ChangesErrorTitle* = "Could not load the changes"
  ApprovalNotRecordedText* = "approval not recorded"
  TestRunsUnavailablePrefix* = "Test runs unavailable: "
    ## The Tests tab's one line when its test-run data cannot be read (W10).
  CancelInTestsPanelText* = "Cancel this run in Test Results"
    ## A queued or running cell's tooltip: the tab has no Cancel (W5).
  TestsLoadingWord* = "Loading test runs\xE2\x80\xA6"
    ## Why a cell cannot be pressed while the test-run data loads.
  SessionNotFoundText* = "Session not found"
    ## The panel's error when the server does not know the session.
  CouldNotReadSessionChangesText* = "Could not read the session's changes"
    ## Code's notice when the diff's read failed.
  DidNotFinishCapturingText* =
    "Agent Harbor did not finish capturing this session's changes"
    ## Code's notice when the server was still capturing the session's
    ## changes after the last read.
  CouldNotReadBranchChangesText* = "Could not read the branch's changes"
  NoBranchChangesText* = "No branch changes are recorded for this session"
  SessionChangesLabel* = "Session changes"
    ## The label of the session diff's range in Code.
  NotInSessionChangesText* = "Not in this session's changes"
    ## The mark of a path committed on the branch that the session's diff
    ## does not touch.
  ChangesRecordPart* = "the changes record"
    ## The part a failed or unrecorded `changes` read leaves unavailable.
  BranchChangesPart* = "the branch's changes"
    ## The part whose route a server does not provide.
  PlanChecksPart* = "the plan's checks"
    ## What the Tests tab would show from a plan.
  ImplementationDetailsPart* = "implementation details"
    ## What the Implementation Details tab would show from a plan.
  SessionChangesPart* = "the session's changes"
    ## What Code shows when the diff's route is not provided.
  ThisFilePart* = "this file"
    ## What a file's diff shows when its route is not provided.
  StillCapturingText* = "Agent Harbor is still capturing this session's changes"
    ## What a reader is told while a source reads the session's changes
    ## again, the server still capturing them.
  ShowTestsPanelTitle* = "Show the Tests panel"
    ## The tooltip of an entry's link to Test Results when `testsLink` is
    ## `tqShowPanel`: it shows the panel and selects nothing. A
    ## `tqSelectTest` link keeps the host's own words.

type
  TestsRequestKind* = enum
    ## What a request to the host's Tests panel asks for.
    tqNone = "none"                ## nothing asked yet
    tqSelectTest = "select-test"   ## show the panel with `testId` selected
    tqShowPanel = "show-panel"     ## show the panel with nothing selected

  TestsRequest* = object
    ## A request that the host show its Tests panel, read through `kind`
    ## and `testId`. Only `selectTestRequest` and `showTestsPanelRequest`
    ## build one (the fields are private), so a `tqSelectTest` request
    ## always carries a non-empty id and a `tqShowPanel` one none; the
    ## default value is `tqNone`, nothing asked.
    kind: TestsRequestKind
    testId: string

  FileDiffState* = enum
    fdNotLoaded = "not-loaded"
    fdLoading = "loading"
    fdLoaded = "loaded"
    fdBinary = "binary"
    fdFailed = "failed"

  ChangesTabView* = object
    tab*: ReviewTab
    label*: string
    compactLabel*: string
    count*: int
    counted*: bool
      ## false for Tests and Implementation Details when the plan is not
      ## served: the tab shows no count (`count` 0, `empty` false).
    empty*: bool
    active*: bool

  SpecCardView* = object
    key*: string          ## what `toggleCard` and the actions name
    tier*: SpecTier
    title*: string        ## a requirement's heading, or a file's path
    path*: string
    stateText*: string    ## the state word: `pending`, `approved … `, `staged`, …
    stateRole*: string    ## `warning`, `success`, `quiet`, `error`
    summary*: string
    sections*: seq[string]
    commits*: seq[string]
    origin*: string       ## tier 1: `operator-distilled`, `branch-commit`, ""
    staged*: bool
    canApprove*: bool     ## pending, with a feedback request open for it
    open*: bool
    showsDiff*: bool
    requestOpen*: bool    ## the Request Changes input is open under it
    confirmingRevert*: bool
      ## Its Undo / Revert was pressed and waits for the reader's
      ## confirmation; nothing has been sent.
    focused*: bool        ## the keyboard is on it (`focus`)
    action*: ActionStatus ## the state of its last action
    actionKind*: OperatorActionKind
      ## Which write its last action is (meaningful unless `action` is idle),
      ## so a host can say `Reverting…` rather than a generic word.
    actionReason*: string

  FileRow* = object
    file*: ChangedFile
    key*: bool            ## one of the plan's key source files
    counts*: string       ## `+a −r`
    selected*: bool
    focused*: bool        ## the keyboard is on it (`focus`)
    mark*: string
      ## Where the file stands between the session's changes and the
      ## branch, when Code shows both: `Not committed on <branch> yet` for a
      ## path the branch has not committed, `Not in this session's changes`
      ## for a committed path the session's diff does not touch; "" when
      ## both hold it, and when Code shows only the diff.
    committedOnly*: bool  ## a committed path the session's diff does not touch

  FileDiffView* = object
    state*: FileDiffState
    file*: ChangedFile
    error*: string

  ChangesTestCell* = object
    ## One Verification entry's test on one offered platform: a mark in the
    ## closed row, a sub-row in the opened one.
    cell*: TestCell
    platform*: string         ## the platform key
    label*: string            ## `Linux x86-64`
    statusWord*: string
    durationText*: string     ## `12 ms`; "" when it has none
    runAbsence*, recordAbsence*: string
      ## Why Run, Record cannot be pressed (the feed's rules); "" when they can.
    recordWaiting*: bool      ## Record waits behind this cell's Run, being sent
    open*: OpenMode           ## the open control's mode and why it cannot
    openTitle*: string
    recordingWord*: string
      ## `recording…`, or the sentence for a recording that was not kept.
    cancelTitle*: string
      ## `Cancel this run in Test Results` while queued or running; "".
    refusal*: string
      ## `Not started: <reason>` for the last press on it that was refused.
    focused*: bool            ## the keyboard is on its sub-row
    unavailable*: string
      ## `Test runs unavailable: <platform>: <error>` when this platform's
      ## catalog read failed (W10, for that platform only); "" when it was
      ## read. The view marks the cell unavailable: Run, Record and an open
      ## control that would record give this reason. Opening a trace already
      ## recorded needs no catalog, so that open control stays available,
      ## with its usual title.

  SpecReadQuestion = object
    ## What `specReadLoad` reads for one answer of the diff: these spec
    ## files, at this snapshot.
    paths: seq[string]
    snapshotId: string

  PendingTraceOpen = object
    testId, platform, traceBefore: string

  DetailsView* = object
    milestoneId*, title*: string
    notes*: string
    keySourceFiles*: seq[KeySourceFile]

  ChangesVM* = ref object of ViewModel
    source: AgentHarborDataSource
    tracker: ActionTracker
    scope*: ReviewScope
    loaded: Signal[bool]
      ## `load` was called: the question of the record and the diff (each
      ## `load` after the first asks them again).
    recordLoad: AsyncValue[TaskReview]
      ## The record: a load's read, or the reread after a confirmed write,
      ## which leaves the diff's file loads in flight.
    diffLoad: AsyncValue[DataResult[SessionDiff]]
      ## The diff's file list; a failed read is an answer here (the panel
      ## shows the record, and Code says why it has no diff), not the
      ## panel's failure, unless the server does not know the session.
    diffAnswer: Signal[SourceAnswer[seq[ChangedFile]]]
      ## The diff's answer shown, with the spec and governance files whose
      ## hunks are read for it (nil while a load is out or after a failed
      ## read): the question of `specFileLoad` and of the reader's file
      ## loads.
    specFileLoad: AsyncValue[seq[FanOutChunk[ChangedFile]]]
      ## The hunks of the spec and governance files, read for each answer
      ## of the diff (tiers 1 and 2 are read from them).
    review: TaskReview
    recordLoaded: bool
    diff: SessionDiff
    diffOk: bool
    diffError: string
    diffMissing: bool
    diffNotProvided: bool
    diffCapturing: bool
    diffUnknown: Signal[bool]
      ## The diff's read answered that the server does not know the session:
      ## the panel's error (`state`, `error`).
    fileStates: seq[(string, FileDiffView)]
    specReads: seq[(string, Option[string])]
      ## The changed spec files read whole after the change, for the diff's
      ## answer shown, by path after the change: the text, or `none` for a
      ## read that failed, was missing or is not supported. A file is listed
      ## once its read has answered; dropped with the diff it was read for.
    specReadAnswer: Signal[SourceAnswer[SpecReadQuestion]]
      ## The spec files to read whole for the diff's answer shown, and the
      ## snapshot to read them at: the question of `specReadLoad`, a new
      ## answer with each answer of the diff (nil while the diff loads
      ## again, and after its read failed).
    specReadLoad: AsyncValue[seq[FanOutChunk[string]]]
      ## Those reads, one per file, asked for each answer of the diff; done
      ## once all have answered (`specReadsPending`).
    tabChosen: bool
    openCards: HashSet[string]
    diffCards: HashSet[string]
    revision*: Signal[int]
      ## Moves whenever the data changes the panel.
    readerRevision*: Signal[int]
      ## Moves whenever the reader opens or closes something.
    readiness*: ReadinessMarks
      ## Per `load`, when each read first shows its answer: `changes-record`,
      ## `changes-diff` (a diff that cannot be read marks nothing) and
      ## `changes-spec-files` (first: the first spec or governance file's
      ## hunks; complete: all of them). A failed read marks nothing.
    state*: Memo[AsyncState]
      ## `asLoading` until the record, the diff and the spec and governance
      ## files' hunks have answered; `asError` when the record cannot be
      ## read or the server does not know the session (derived from the
      ## loads).
    error*: Memo[string]
      ## The panel's error with `asError`: `Session not found` for a session
      ## the server does not know, else why the record could not be read.
    activeTab*: Signal[ReviewTab]
    milestone*: Signal[string]
      ## The milestone in scope; "" for all milestones.
    filter*: Signal[StatusFilter]
    query*: Signal[string]
    base*: Signal[string]
      ## The base the diff is shown against (`MergeBase` by default).
    selectedFile*: Signal[string]
    requestCard*: Signal[string]
      ## The card whose Request Changes input is open ("" for none).
    requestText*: Signal[string]
    revertCard*: Signal[string]
      ## The card whose Undo / Revert waits for confirmation ("" for none).
    editorRequest*: Signal[string]
    editorRequests*: Signal[int]
      ## Moves each time a file is asked to open in the editor.
    focus*: Signal[string]
      ## The item the keyboard is on in the tab shown: a spec card's key in
      ## Spec Changes, a file's path in Code, an entry (`entryKey`) or an
      ## opened entry's sub-row (`<entry>@<platform key>`) in Tests ("" for
      ## none). The reader's, kept on `restart`; changing the tab clears it.
    feed: TestRunFeed
    ownsFeed: bool
    openEntries: HashSet[string]
    refusals: seq[(string, string)]
      ## A sub-row's key, why its last press was not started.
    pendingOpens: seq[PendingTraceOpen]
    serverOrigin*: string
      ## The session's server, for a trace given as an https link.
    shiftHeld*: Signal[bool]
      ## The host reports Shift held: the open controls record again (D9).
    placement*: Signal[PlacementContext]
      ## Where a trace opens, as the host reports it.
    requestedTrace*: Signal[TraceRequest]
      ## The last trace the host was asked to open, for its trace opener.
    traceRequests*: Signal[int]
      ## Moves each time a trace is asked to open.
    testsRequest*: Signal[TestsRequest]
      ## The last request that the host show its Tests panel: a test to
      ## select or the panel with nothing selected; `tqNone` until the
      ## first.
    testsRequests*: Signal[int]
      ## Moves each time it is asked.

proc specReadsPending(vm: ChangesVM): bool =
  ## Tracked: the panel waits for the changed spec files read whole
  ## (`specReadLoad` asked for the diff's answer shown and not done yet).
  ## This is the one place that wait is decided: `state` stays `asLoading`
  ## and the tiers stay empty while it holds, so the cards are drawn once,
  ## from the answers, and never renamed in front of the reader. The wait is
  ## unbounded, as the panel's wait for its diff read is: a read that never
  ## answers keeps the panel loading. A limit on it belongs here.
  not vm.specReadAnswer.val.isNil and not vm.specReadLoad.done

proc foldRecord(vm: ChangesVM; review: TaskReview)
proc foldSpecRead(vm: ChangesVM; q: SpecReadQuestion; chunk: FanOutChunk[string])
proc foldDiff(vm: ChangesVM; answer: DataResult[SessionDiff])
proc foldFile(vm: ChangesVM; files: seq[ChangedFile]; chunk: FanOutChunk[ChangedFile])
proc settleLoad(vm: ChangesVM)
proc fileErrorText(path: string; answer: DataResult[ChangedFile]): string
proc checkPendingOpens(vm: ChangesVM)

proc newChangesVM*(source: AgentHarborDataSource; scope: ReviewScope;
                   tracker: ActionTracker = nil; feed: TestRunFeed = nil): ChangesVM =
  ## The change of `scope` (a task's plan and a session's diff) over
  ## `source`; nothing loads until `load`. The Tests tab's runs come from
  ## `feed` when one is given (a host that also shows the Tests panel passes
  ## the same feed and tracker), else from a feed of its own over `source`
  ## for the scope's session, made with the panel and ended with it. The
  ## tracker is `tracker`, else the given feed's, else a new one.
  withViewModel proc(dispose: proc()): ChangesVM =
    let t = if not tracker.isNil: tracker
            elif not feed.isNil: feed.tracker
            else: newActionTracker()
    # A feed of the panel's own is scoped to the session alone: the panel
    # reads the record itself and joins its own entries (`entryTest`), so
    # the feed asks for no record of its own, and the panel's reads are what
    # they were before it had a feed.
    let f = if feed.isNil: newTestRunFeed(source, ReviewScope(sessionId: scope.sessionId), t)
            else: feed
    let vm = ChangesVM(source: source, scope: scope,
              tracker: t, feed: f, ownsFeed: feed.isNil,
              openEntries: initHashSet[string](),
              shiftHeld: createSignal(false),
              placement: createSignal(PlacementContext()),
              requestedTrace: createSignal(TraceRequest()), traceRequests: createSignal(0),
              testsRequest: createSignal(TestsRequest(kind: tqNone)), testsRequests: createSignal(0),
              loaded: createSignal(false),
              diffAnswer: createSignal(SourceAnswer[seq[ChangedFile]](nil)),
              specReadAnswer: createSignal(SourceAnswer[SpecReadQuestion](nil)),
              openCards: initHashSet[string](), diffCards: initHashSet[string](),
              revision: createSignal(0), readerRevision: createSignal(0),
              readiness: newReadinessMarks("agent-harbor:"),
              activeTab: createSignal(rtSpecChanges), milestone: createSignal(""),
              filter: createSignal(sfAll), query: createSignal(""),
              base: createSignal(MergeBase), selectedFile: createSignal(""),
              requestCard: createSignal(""), requestText: createSignal(""),
              revertCard: createSignal(""), diffUnknown: createSignal(false),
              editorRequest: createSignal(""), editorRequests: createSignal(0),
              focus: createSignal(""))
    let loaded = vm.loaded
    proc asked(): Option[bool] =
      if loaded.val: some(true) else: none(bool)
    vm.recordLoad = createSourceLoad[bool, TaskReview](asked,
      proc(_: bool; done: ReviewCallback) =
        vm.source.loadReviewRecord(vm.scope, proc(answer: DataResult[TaskReview]) =
          # A record the source does not hold is a task with no plan: an
          # answer (only the diff is shown), not the panel's failure.
          if answer.missing: done(success(TaskReview(hasPlan: false)))
          else: done(answer)),
      proc(_: bool; review: TaskReview) = vm.foldRecord(review),
      vm.readiness, "changes-record")
    vm.diffLoad = createSourceLoad[bool, DataResult[SessionDiff]](asked,
      proc(_: bool; done: proc(answer: DataResult[DataResult[SessionDiff]]) {.closure.}) =
        # The base shown when the load is asked (`selectBase` loads again).
        vm.source.loadChangeDiff(vm.scope.sessionId, vm.base.val,
          proc(answer: DataResult[SessionDiff]) = done(success(answer))),
      proc(_: bool; answer: DataResult[SessionDiff]) = vm.foldDiff(answer))
    let diffAnswer = vm.diffAnswer
    vm.specFileLoad = createChainedFanOut[seq[ChangedFile], ChangedFile, ChangedFile](
      proc(): SourceAnswer[seq[ChangedFile]] = diffAnswer.val,
      proc(files: seq[ChangedFile]): seq[ChangedFile] = files,
      proc(_: seq[ChangedFile]; f: ChangedFile; done: FileDiffCallback) =
        # The fan-out keeps a failure's text alone, so the panel's text is
        # put in before it.
        let path = f.path
        vm.source.loadFileDiff(vm.scope.sessionId, vm.base.val, path,
          proc(answer: DataResult[ChangedFile]) =
            if answer.ok: done(answer)
            else: done(failure[ChangedFile](fileErrorText(path, answer)))),
      proc(files: seq[ChangedFile]; chunk: FanOutChunk[ChangedFile]) =
        vm.foldFile(files, chunk),
      proc(_: seq[ChangedFile]) = vm.settleLoad(),
      marks = vm.readiness, element = "changes-spec-files")
    # The spec files read whole, as IsoNim's own fan-out: one read per file
    # for each answer of the diff, a second answer to one read and every
    # answer for a replaced answer dropped by it, `done` once all answered.
    # A failed, missing or unsupported read is an answer: the file is
    # unread, and its lines fall back.
    let specReadAnswer = vm.specReadAnswer
    vm.specReadLoad = createChainedFanOut[SpecReadQuestion, string, string](
      proc(): SourceAnswer[SpecReadQuestion] = specReadAnswer.val,
      proc(q: SpecReadQuestion): seq[string] = q.paths,
      proc(q: SpecReadQuestion; path: string; done: FileContentCallback) =
        vm.source.loadFileContent(vm.scope.sessionId, path, q.snapshotId, done),
      proc(q: SpecReadQuestion; chunk: FanOutChunk[string]) =
        vm.foldSpecRead(q, chunk),
      proc(_: SpecReadQuestion) = vm.settleLoad())
    let recordLoad = vm.recordLoad
    let diffLoad = vm.diffLoad
    let specFileLoad = vm.specFileLoad
    let diffUnknown = vm.diffUnknown
    vm.state = createMemo(proc(): AsyncState =
      let record = asyncStateOf(recordLoad.status)
      let diff = asyncStateOf(diffLoad.status)
      # A session the server does not know is the panel's error, as a
      # record that cannot be read is.
      if record == asError or diffUnknown.val: asError
      elif record == asIdle: asIdle
      elif record != asReady or diff != asReady: asLoading
      elif diffAnswer.val.isNil: asReady   # the diff could not be read
      elif specFileLoad.done and not vm.specReadsPending: asReady
      else: asLoading)
    vm.error = createMemo(proc(): string =
      if diffUnknown.val: SessionNotFoundText else: recordLoad.error)
    # The opens waiting for their recording are checked by an effect over
    # the feed's data, made with the panel and disposed with it; the check
    # runs untracked, so the request it writes does not run it again.
    createEffect proc() =
      discard f.generation
      untrack(proc() = vm.checkPendingOpens())
    onCleanup proc() =
      if vm.ownsFeed: f.close()
    vm

proc tracker*(vm: ChangesVM): ActionTracker = vm.tracker
proc feed*(vm: ChangesVM): TestRunFeed =
  ## The test runs the Tests tab reads (shared with the Tests panel when the
  ## host passed one).
  vm.feed

proc bump(vm: ChangesVM) =
  vm.revision.val = vm.revision.val + 1

proc bumpReader(vm: ChangesVM) =
  vm.readerRevision.val = vm.readerRevision.val + 1

# ---------------------------------------------------------------------------
# What is in scope
# ---------------------------------------------------------------------------

proc notAvailableText*(part: string): string =
  ## What a part the server cannot serve says where it would be.
  "Not available: this Agent Harbor version does not provide " & part

proc couldNotReadText*(path: string): string = "Could not read " & path

proc fileErrorText(path: string; answer: DataResult[ChangedFile]): string =
  ## Where a file's hunks would be, why they are not: the route absent from
  ## this server, a file the source does not hold (its own reason), or a
  ## read that failed (`Could not read <file>`; the reason is the source's
  ## to log).
  if answer.notProvided: notAvailableText(ThisFilePart)
  elif answer.missing: answer.error
  else: couldNotReadText(path)

proc nothingWaitingText*(branch: string): string =
  "Nothing on " & branch & " is waiting to land, or Agent Harbor found no " &
    "branch to compare it with"

proc commitsAddUpToNothingText*(branch: string): string =
  "The commits on " & branch & " add up to no file changes"

proc committedOnText*(branch: string): string = "Committed on " & branch
proc notCommittedYetText*(branch: string): string =
  "Not committed on " & branch & " yet"

proc unavailableText*(part: UnavailablePart): string =
  ## What an unavailable part says where it would be.
  case part.reason
  of urNotServed, urNotProvided: notAvailableText(part.name)
  of urCouldNotRead:
    if part.name == ChangesRecordPart: CouldNotReadBranchChangesText
    else: "Could not read " & part.name
  of urNotRecorded: NoBranchChangesText

proc isBranchPart(name: string): bool =
  ## A part of the branch's record, not of the plan.
  name in [ChangesRecordPart, BranchChangesPart]

proc planNotServed(vm: ChangesVM): bool =
  ## The source cannot serve the task's plan (`hasPlan` false, parts
  ## `unavailable`): all four tabs show, and Tests and Implementation
  ## Details say they are not available.
  vm.recordLoaded and not vm.review.hasPlan and vm.review.unavailable.len > 0

proc branchShown(vm: ChangesVM): bool =
  ## Code shows the branch's committed range beside the session's changes.
  vm.diffOk and vm.review.changes.isSome and vm.review.changes.get.branch.len > 0

proc committedOnlyFiles(vm: ChangesVM): seq[ChangedFile] =
  ## The paths committed on the branch that the session's diff does not
  ## touch, in the record's order, when Code shows the branch's range.
  if not vm.branchShown: return
  let committed = vm.review.changes.get.record
  for files in [committed.specFiles, committed.testFiles,
                committed.implementationFiles, committed.otherFiles]:
    for f in files:
      if vm.diff.diff.fileIndex(f.path) >= 0: continue
      var seen = false
      for c in result:
        if c.path == f.path: seen = true
      if seen: continue
      result.add ChangedFile(path: f.path, status: (case f.status
        of "added": csAdded
        of "deleted": csDeleted
        else: csModified))

proc codeFiles(vm: ChangesVM): seq[ChangedFile] =
  ## Code's files before the filter: the session diff's, then the branch's
  ## committed paths the diff does not touch.
  vm.diff.diff.files & vm.committedOnlyFiles

proc hasPlan*(vm: ChangesVM): bool =
  ## Tracked: the task has a plan (all four tabs) rather than only a diff.
  discard vm.revision.val
  vm.recordLoaded and vm.review.hasPlan

proc milestonesInScope(vm: ChangesVM): seq[ReviewMilestone] =
  if not vm.review.hasPlan: return @[]
  vm.review.record.scopeOf(vm.milestone.val)

proc milestoneChoices*(vm: ChangesVM): seq[(string, string)] =
  ## Tracked: the milestone selector: `All milestones` ("") then one entry
  ## per milestone of the record, as (id, label).
  discard vm.revision.val
  result.add ("", "All milestones")
  if vm.review.hasPlan:
    for m in vm.review.record.milestones:
      result.add (m.id, m.id & ": " & m.title)

proc reviewDiff(vm: ChangesVM): ChangeDiff =
  ## The change's file list with the hunks of every file loaded so far.
  result = vm.diff.diff
  for f in result.files.mitems:
    for (path, view) in vm.fileStates:
      if path == f.path and view.state == fdLoaded:
        f = view.file

proc linesOf(text: string): seq[string] =
  ## A file's lines as a hunk numbers them from 1 (as nim-agents' tier 1
  ## splits a file read whole): split at every line end, without the empty
  ## piece after the last one.
  result = text.splitLines
  if text.len == 0 or text[^1] in {'\n', '\r'}: result.setLen(result.len - 1)

proc undoHunks(file: ChangedFile; resulting: string): Option[string] =
  ## The file before the change, rebuilt from the file after it
  ## (`resulting`) by undoing `file`'s hunks: the lines between hunks are
  ## kept, each hunk's added lines dropped and its removed lines put back.
  ## `none` unless it is exact: every context and added line must be the
  ## resulting file's line at its new number, every context and removed line
  ## must land at its old number, each hunk must start where its header
  ## says on both sides (the lines before it copied unchanged), and the
  ## hunks must come in file order.
  ## A file whose hunks are not loaded, or one `mergeBaseRelative` joined
  ## from two diffs (its hunks count in two different files), is `none`
  ## too. Never a guess: a side that cannot be rebuilt exactly is unread.
  ## The text ends every line with a line feed; tier 1 reads only its lines.
  if not file.hasHunks: return none(string)
  var committed, uncommitted = false
  for h in file.hunks:
    if h.origin == coCommitted: committed = true
    if h.origin == coUncommitted: uncommitted = true
  if committed and uncommitted: return none(string)
  let after = linesOf(resulting)
  var before: seq[string]
  var used = 0   # how many of `after`'s lines are behind us
  for h in file.hunks:
    # The lines before the hunk, unchanged, up to where its header puts it
    # in each file: line `start - 1` ends the gap, or line `start` itself
    # for a side with no lines (git's convention for `-n,0` and `+n,0`).
    # Without this, a hunk with no context and no added line would be
    # placed by its old numbers alone, and a drift between its two sides
    # would go unseen.
    let newGap = if h.newCount == 0: h.newStart else: h.newStart - 1
    let oldGap = if h.oldCount == 0: h.oldStart else: h.oldStart - 1
    if used > newGap or newGap > after.len: return none(string)
    while used < newGap:
      before.add after[used]
      inc used
    if before.len != oldGap: return none(string)
    for l in h.lines:
      case l.kind
      of dlNoNewline: discard
      of dlContext, dlRemoved:
        # The unchanged lines up to this one are in both files.
        while before.len + 1 < l.oldLine:
          if used >= after.len: return none(string)
          before.add after[used]
          inc used
        if before.len + 1 != l.oldLine: return none(string)
        if l.kind == dlContext:
          if used + 1 != l.newLine or used >= after.len or
              after[used] != l.text: return none(string)
          inc used
        before.add l.text
      of dlAdded:
        while used + 1 < l.newLine:
          if used >= after.len: return none(string)
          before.add after[used]
          inc used
        if used + 1 != l.newLine or used >= after.len or after[used] != l.text:
          return none(string)
        inc used
  while used < after.len:
    before.add after[used]
    inc used
  var text = ""
  for line in before: text.add line & "\n"
  some(text)

proc specReadOf(vm: ChangesVM; path: string): Option[string] =
  for (p, text) in vm.specReads:
    if p == path: return text
  none(string)

proc wholeFiles(vm: ChangesVM; diff: ChangeDiff): seq[WholeFile] =
  ## The changed spec files of `diff` read whole, as nim-agents' `WholeFile`
  ## wants each side: an added file's base is "", a deleted file's result is
  ## "" and its base is its removed lines; any other file's result is its
  ## read and its base that read with the hunks undone. A side that was not
  ## read, or not rebuilt exactly, is `none`.
  for f in diff.files:
    if f.binary or not (f.path.isSpecFile or f.oldPath.isSpecFile): continue
    var w = WholeFile(path: f.path)
    if f.status == csDeleted:
      w.resulting = some("")
      w.base = undoHunks(f, "")
    else:
      w.resulting = vm.specReadOf(f.path)
      if f.status == csAdded: w.base = some("")
      elif w.resulting.isSome: w.base = undoHunks(f, w.resulting.get)
    result.add w

proc tierCards(vm: ChangesVM): seq[SpecCard] =
  ## The Spec Changes tab's cards; none while the spec files' reads are out
  ## (`specReadsPending`), so the tab is drawn once, from their answers.
  if vm.specReadsPending: return @[]
  let diff = vm.reviewDiff
  specCards(vm.milestonesInScope, diff, hasPlan = vm.review.hasPlan,
            staged = vm.review.record.stagedCards, files = vm.wholeFiles(diff))

proc tabList(vm: ChangesVM): seq[ReviewTab] =
  tabsOf(vm.recordLoaded and (vm.review.hasPlan or vm.planNotServed))

proc counted(vm: ChangesVM; tab: ReviewTab): bool =
  ## A plan's tab shows no count when the plan is not served.
  tab notin {rtTests, rtImplementation} or not vm.planNotServed

proc countOf(vm: ChangesVM; tab: ReviewTab): int =
  case tab
  of rtSpecChanges: vm.tierCards.len
  else: tabCount(tab, vm.milestonesInScope, [], vm.diff.diff)

# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

proc settleLoad(vm: ChangesVM) =
  ## Called as each read answers: once all have (`state` reads `asReady`,
  ## derived from the loads), on its first load the panel opens on the
  ## first tab with content.
  if vm.state.val != asReady: return
  let tabs = vm.tabList
  if not vm.tabChosen:
    var counts: seq[int]
    for t in tabs: counts.add vm.countOf(t)
    vm.activeTab.val = firstTabWithContent(tabs, counts)
    vm.tabChosen = true
  elif vm.activeTab.val notin tabs and tabs.len > 0:
    vm.activeTab.val = tabs[0]
  vm.bump()

proc setFileState(vm: ChangesVM; path: string; view: FileDiffView) =
  for entry in vm.fileStates.mitems:
    if entry[0] == path:
      entry[1] = view
      vm.bump()
      return
  vm.fileStates.add (path, view)
  vm.bump()

proc fileView(f: ChangedFile; answer: DataResult[ChangedFile]): FileDiffView =
  if answer.ok: FileDiffView(state: fdLoaded, file: answer.value)
  else: FileDiffView(state: fdFailed, file: f, error: fileErrorText(f.path, answer))

proc fetchFile(vm: ChangesVM; path: string) =
  ## Loads one file the reader opened, for the diff's answer shown. While
  ## the diff loads again (no answer shown) the file waits, loading, and is
  ## asked once the diff answers (`foldDiff`). An answer that comes after a
  ## newer load of the diff (a reload, a base change, a restart) or after
  ## the panel's disposal moves nothing (`whileAnswered`).
  let at = vm.diff.diff.fileIndex(path)
  if at < 0: return
  let f = vm.diff.diff.files[at]
  if f.binary:
    vm.setFileState(path, FileDiffView(state: fdBinary, file: f))
    return
  vm.setFileState(path, FileDiffView(state: fdLoading, file: f))
  let asked = untrack(proc(): SourceAnswer[seq[ChangedFile]] = vm.diffAnswer.val)
  if asked.isNil: return
  let target = vm
  let diffAnswer = vm.diffAnswer
  vm.source.loadFileDiff(vm.scope.sessionId, vm.base.val, path,
    whileAnswered(proc(): SourceAnswer[seq[ChangedFile]] = diffAnswer.val, asked,
      proc(answer: DataResult[ChangedFile]) =
        if target.isDisposed: return
        target.setFileState(path, fileView(f, answer))))

proc foldSpecRead(vm: ChangesVM; q: SpecReadQuestion; chunk: FanOutChunk[string]) =
  ## One spec file read whole, for the diff's answer shown (the fan-out
  ## passes on no other): its text, or `none` when the read failed.
  let text =
    if chunk.outcome.kind == OutcomeKind.answered: some(chunk.outcome.value)
    else: none(string)
  vm.specReads.add (q.paths[chunk.index], text)
  vm.bump()

proc specReadPaths(diff: SessionDiff): seq[string] =
  ## The changed spec files read whole, the way nim-agents picks spec files
  ## (`isSpecFile` on either path): all but a binary one (no lines) and a
  ## deleted one (nothing after the change; its hunks hold it whole). Each
  ## path once: the fan-out reads every path listed, a repeated one twice.
  for f in diff.diff.files:
    if f.binary or f.status == csDeleted: continue
    if (f.path.isSpecFile or f.oldPath.isSpecFile) and f.path notin result:
      result.add f.path

proc readSnapshotOf(diff: SessionDiff): string =
  ## The snapshot the spec files are read at: the one the diff's new line
  ## numbers count in, by id, else by content id; "" when the diff names
  ## neither. The head is never read in its place: it may have moved since
  ## the diff was read, and a change outside the hunks' lines would then
  ## pass every check and place a line under the wrong requirement.
  if diff.snapshot.id.len > 0: diff.snapshot.id else: diff.snapshot.contentId

proc foldRecord(vm: ChangesVM; review: TaskReview) =
  vm.review = review
  vm.recordLoaded = true
  vm.settleLoad()

proc foldDiff(vm: ChangesVM; answer: DataResult[SessionDiff]) =
  ## The diff's file list; its spec and governance files without hunks are
  ## read next (`specFileLoad`), and its spec files whole (`specReadLoad`,
  ## pinned to the snapshot its hunks count in, `readSnapshotOf`: each file
  ## read is the one the hunks were made against, or no file at all), for
  ## this answer. The files read whole for an earlier answer are dropped:
  ## they may not be this diff's.
  vm.specReads = @[]
  vm.diffMissing = answer.missing
  vm.diffNotProvided = answer.notProvided
  vm.diffCapturing = answer.stillCapturing
  vm.diffUnknown.val = answer.sessionUnknown
  if answer.ok:
    vm.diff = answer.value
    vm.diffOk = true
    vm.diffError = ""
    var specFiles: seq[ChangedFile]
    for f in answer.value.diff.files:
      if f.hasHunks or f.binary: continue
      if f.path.isSpecFile or f.oldPath.isSpecFile or f.path.isGovernanceFile or
          f.oldPath.isGovernanceFile:
        specFiles.add f
    # No snapshot named: nothing is read, and the spec files fall back.
    let snapshotId = readSnapshotOf(answer.value)
    let paths = if snapshotId.len > 0: specReadPaths(answer.value) else: @[]
    # Both questions are shown in one batch, so no reader sees the diff's
    # answer before its spec reads are asked.
    batch proc() =
      vm.specReadAnswer.val = answerOf(SpecReadQuestion(paths: paths,
                                                        snapshotId: snapshotId))
      vm.diffAnswer.val = answerOf(specFiles)
    # By hand: the async value would mark a diff that cannot be read too.
    vm.readiness.markComplete("changes-diff")
  else:
    vm.diff = SessionDiff()
    vm.diffOk = false
    vm.diffError = answer.error
  # The files the reader opened whose load a reload withdrew, or that were
  # opened while the diff loaded again: asked for this answer, unless the
  # change no longer touches them (or its diff cannot be read).
  var waiting: seq[string]
  var kept: seq[(string, FileDiffView)]
  for entry in vm.fileStates:
    if entry[1].state == fdLoading: waiting.add entry[0] else: kept.add entry
  vm.fileStates = kept
  for path in waiting: vm.fetchFile(path)
  vm.settleLoad()

proc foldFile(vm: ChangesVM; files: seq[ChangedFile]; chunk: FanOutChunk[ChangedFile]) =
  ## A spec or governance file's hunks, read with the diff.
  let f = files[chunk.index]
  let view =
    if chunk.outcome.kind == OutcomeKind.answered:
      FileDiffView(state: fdLoaded, file: chunk.outcome.value)
    else: FileDiffView(state: fdFailed, file: f, error: chunk.outcome.error)
  vm.setFileState(f.path, view)

proc load*(vm: ChangesVM) =
  ## Loads the record and the diff's file list; `asLoading` until both
  ## answer, with the spec and governance files' hunks. A load while one is
  ## out replaces it: an answer for the earlier one moves nothing. Starts the
  ## readiness marks again.
  vm.readiness.beginLoad()
  vm.feed.load()
  # The diff's answer is withdrawn until this load's: the spec files and the
  # files the reader opened still out for it now write nothing (a file
  # still loading is asked again for the new answer, `foldDiff`).
  # The withdrawal and the new loads are one batch: a signal write outside
  # a batch updates every reader before it returns, so between them `state`
  # would read the record and the diff ready with no answer shown, which is
  # its "the diff could not be read" ready, and a view would draw an empty
  # panel in the middle of a reload. A source that answers at once still
  # answers inside the batch, and the batch ends with its state.
  batch proc() =
    vm.diffAnswer.val = nil
    vm.specReadAnswer.val = nil
    vm.diffUnknown.val = false
    if untrack(proc(): bool = vm.loaded.val):
      vm.recordLoad.refresh(pending = true)
      vm.diffLoad.refresh(pending = true)
    else:
      vm.loaded.val = true

proc restart*(vm: ChangesVM) =
  ## Starts over: what the data put in is dropped and loads again; what the
  ## reader set is kept (a card, a file or a milestone that no longer exists
  ## is simply not shown).
  # One batch with the load, for the reason `load` gives: the data is
  # dropped while the old answers are still shown, and a reader updated in
  # between would see the panel ready with nothing in it.
  batch proc() =
    vm.review = TaskReview()
    vm.recordLoaded = false
    vm.diff = SessionDiff()
    vm.diffOk = false
    vm.diffError = ""
    vm.diffMissing = false
    vm.diffNotProvided = false
    vm.diffCapturing = false
    vm.fileStates = @[]
    # The spec files read whole stay until `load` withdraws the diff's
    # answer and the next answer drops them (`foldDiff`): dropping them
    # here, with the old answer still shown, could read the panel ready on
    # the fallback.
    vm.bump()
    vm.load()

proc reloadRecord(vm: ChangesVM) =
  ## The record again, after a confirmed write; the diff, its file loads
  ## and the reader's state stay, and so does the state shown.
  if vm.state.val != asReady: return
  vm.recordLoad.refresh()

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

proc notice*(vm: ChangesVM): string =
  ## Tracked: the notice a view centres instead of the active tab's content;
  ## "" when it shows content or the error block.
  discard vm.revision.val
  case vm.state.val
  of asLoading: ChangesLoadingNotice
  of asReady:
    case vm.activeTab.val
    of rtSpecChanges:
      if vm.countOf(rtSpecChanges) == 0: NoSpecChangesText else: ""
    of rtTests:
      if not vm.counted(rtTests): notAvailableText(PlanChecksPart)
      elif vm.countOf(rtTests) == 0: NoTestsText
      else: ""
    of rtImplementation:
      if not vm.counted(rtImplementation): notAvailableText(ImplementationDetailsPart)
      elif vm.countOf(rtImplementation) == 0: NoImplementationDetailsText
      else: ""
    of rtCode:
      if not vm.diffOk:
        # A diff the source does not hold is a session with no diff; a
        # route found absent, a capture that did not finish and a failed
        # read each say so.
        if vm.diffNotProvided: notAvailableText(SessionChangesPart)
        elif vm.diffCapturing: DidNotFinishCapturingText
        elif vm.diffMissing: NoDiffDataText
        else: CouldNotReadSessionChangesText
      elif vm.codeFiles.len == 0: NoChangesText
      else: ""
  else: ""

proc tabs*(vm: ChangesVM): seq[ChangesTabView] =
  ## Tracked: the tab bar, in the reviewer's order, each with its count.
  discard vm.revision.val
  let active = vm.activeTab.val
  for t in vm.tabList:
    let shown = vm.counted(t)
    let n = if shown: vm.countOf(t) else: 0
    result.add ChangesTabView(tab: t, label: tabLabel(t), compactLabel: tabLabel(t, true),
                              count: n, counted: shown, empty: shown and n == 0,
                              active: t == active)

proc keyOf(card: SpecCard): string =
  case card.tier
  of stSpec: "spec:" & card.entry.milestoneId & ":" & card.entry.spec
  else:
    $card.tier & ":" & card.fromDiff.path & ":" & card.fromDiff.requirement &
      (if card.fromDiff.staged: ":staged" else: "")

proc requestFor(vm: ChangesVM; entry: SpecChange): string =
  for q in vm.review.approvalRequests:
    if q.spec == entry.spec and (q.milestoneId.len == 0 or q.milestoneId == entry.milestoneId):
      return q.feedbackId
  ""

proc actionTarget(vm: ChangesVM; path: string): string =
  "spec:" & vm.scope.taskId & ":" & path

proc specCards*(vm: ChangesVM): seq[SpecCardView] =
  ## Tracked: the Spec Changes tab, tier by tier (requirements, governance,
  ## specs), with each card's state and what the reader opened.
  discard vm.revision.val
  discard vm.readerRevision.val
  discard vm.tracker.revision.val
  for card in vm.tierCards:
    var v = SpecCardView(key: card.keyOf, tier: card.tier)
    case card.tier
    of stSpec:
      let e = card.entry
      v.title = e.spec
      v.path = e.spec
      v.summary = e.summary
      v.sections = e.sections
      v.commits = e.commits
      v.stateText = approvalText(e.approval)
      v.stateRole =
        case e.approval.state
        of apPending: "warning"
        of apApproved: "success"
        of apEditorial, apUnstructured: "quiet"
        of apMalformed: "error"
      v.canApprove = e.approval.state == apPending and vm.requestFor(e).len > 0
    else:
      let c = card.fromDiff
      v.title = if c.requirement.len > 0: c.heading else: c.path
      v.path = c.path
      v.origin = c.origin
      v.staged = c.staged
      v.stateText = if c.staged: "staged" else: $c.change
      v.stateRole = if c.staged: "warning" else: "quiet"
    v.open = v.key in vm.openCards
    v.showsDiff = v.key in vm.diffCards
    v.requestOpen = vm.requestCard.val == v.key
    v.confirmingRevert = vm.revertCard.val == v.key
    v.focused = vm.focus.val == v.key
    let entry = vm.tracker.entryOf(vm.actionTarget(v.path))
    v.action = entry.status
    v.actionKind = entry.action.kind
    v.actionReason = entry.reason
    result.add v

proc cardDiff*(vm: ChangesVM; key: string): seq[DiffHunk] =
  ## Tracked: the hunks a card's Diff side shows: a tier-1 or tier-2 card's
  ## own hunks, a spec card's file's hunks once that file is loaded.
  discard vm.revision.val
  for card in vm.tierCards:
    if card.keyOf != key: continue
    if card.tier != stSpec: return card.fromDiff.hunks
    for (path, view) in vm.fileStates:
      if path == card.entry.spec: return view.file.hunks
    let found = vm.diff.diff.specDiff(card.entry.spec)
    if found.found: return found.file.hunks

proc tests*(vm: ChangesVM): seq[TestGroup] =
  ## Tracked: the Tests tab, by milestone, failing first.
  discard vm.revision.val
  testGroups(vm.milestonesInScope)

proc details*(vm: ChangesVM): seq[DetailsView] =
  ## Tracked: the Implementation Details tab: each milestone's notes, as
  ## written, and its key source files.
  discard vm.revision.val
  for m in vm.milestonesInScope:
    if m.implementationDetails.len == 0 and m.keySourceFiles.len == 0: continue
    result.add DetailsView(milestoneId: m.id, title: m.title,
                           notes: m.implementationDetails,
                           keySourceFiles: m.keySourceFiles)

proc bases*(vm: ChangesVM): seq[DiffBase] =
  ## Tracked: the base selector's choices; one choice means no selector.
  discard vm.revision.val
  vm.diff.bases

proc baseLabel*(vm: ChangesVM): string =
  discard vm.revision.val
  vm.diff.base.label

proc shownFiles(vm: ChangesVM): seq[ChangedFile] =
  let keys = keySourcePaths(vm.milestonesInScope)
  filterFiles(orderKeyFilesFirst(vm.diff.diff.files, keys) & vm.committedOnlyFiles,
              vm.filter.val, vm.query.val)

proc files*(vm: ChangesVM): seq[FileRow] =
  ## Tracked: the Code tab's rows: key source files first, then the diff's
  ## order, then, when the branch's committed range is shown, the
  ## committed paths the diff does not touch; through the filter and the
  ## search. Each row is marked where it stands between the two ranges.
  discard vm.revision.val
  let keys = keySourcePaths(vm.milestonesInScope)
  let selected = vm.selectedFile.val
  let focus = vm.focus.val
  let ranges = vm.branchShown
  var committed: seq[string]
  var branch = ""
  if ranges:
    committed = vm.review.changes.get.record.committedPaths
    branch = vm.review.changes.get.branch
  for f in vm.shownFiles:
    let inDiff = vm.diff.diff.fileIndex(f.path) >= 0
    let mark =
      if not ranges: ""
      elif not inDiff: NotInSessionChangesText
      elif f.path in committed or (f.oldPath.len > 0 and f.oldPath in committed): ""
      else: notCommittedYetText(branch)
    result.add FileRow(file: f, key: f.isKeyFile(keys), counts: countsText(f.added, f.removed),
                       selected: f.path == selected, focused: f.path == focus,
                       mark: mark, committedOnly: ranges and not inDiff)

proc rangeLabels*(vm: ChangesVM): seq[string] =
  ## Tracked: the labels of the two ranges Code shows, the session's
  ## changes and what is committed on the branch; none when it shows only
  ## the diff.
  discard vm.revision.val
  if vm.branchShown:
    @[SessionChangesLabel, committedOnText(vm.review.changes.get.branch)]
  else: @[]

proc branchHeader*(vm: ChangesVM): string =
  ## Tracked: `<repo> · <branch> · <stage>`, the session's alias after the
  ## branch when it has one; "" when the source read no branch.
  discard vm.revision.val
  if vm.review.changes.isNone: return ""
  let c = vm.review.changes.get
  if c.branch.len == 0: return ""
  const dot = " \xC2\xB7 "
  c.repo & dot & c.branch & (if c.sessionAlias.len > 0: " (" & c.sessionAlias & ")" else: "") &
    dot & c.stageLabel

proc branchNotice*(vm: ChangesVM): string =
  ## Tracked: what the branch's record says when it holds nothing to show,
  ## or why it is not shown: `No branch changes are recorded for this
  ## session`, `Nothing on <branch> is waiting to land, …`, `The commits on
  ## <branch> add up to no file changes`, `Could not read the branch's
  ## changes` or that the server does not provide it; "" otherwise.
  discard vm.revision.val
  if vm.review.changes.isSome:
    let c = vm.review.changes.get
    if c.branch.len == 0: NoBranchChangesText
    elif c.record.isEmpty and c.byCommit.len == 0: nothingWaitingText(c.branch)
    elif c.record.isEmpty: commitsAddUpToNothingText(c.branch)
    else: ""
  else:
    for part in vm.review.unavailable:
      if part.name.isBranchPart:
        return unavailableText(part)
    ""

proc filesNotice*(vm: ChangesVM): string =
  ## Tracked: `No files match the current filters` when the filter hides
  ## every file Code has, the branch's committed paths included.
  discard vm.revision.val
  if vm.diffOk and vm.codeFiles.len > 0 and vm.shownFiles.len == 0:
    NoMatchingFilesText
  else: ""

proc summaryLine*(vm: ChangesVM): string =
  ## Tracked: `3 files changed +12 −3`, `No changes`, `No diff data`.
  discard vm.revision.val
  summaryText(vm.diff.diff, vm.diffOk)

proc rollUp*(vm: ChangesVM; ended: bool): string =
  ## Tracked: the session's `n files +a −r` beside its name, for an ended
  ## session with changes; "" otherwise.
  discard vm.revision.val
  rollUpText(vm.diff.diff, ended, vm.diffOk)

proc fileDiff*(vm: ChangesVM; path: string): FileDiffView =
  ## Tracked: one file's diff and its state.
  discard vm.revision.val
  for (p, view) in vm.fileStates:
    if p == path: return view
  let at = vm.diff.diff.fileIndex(path)
  if at < 0:
    for f in vm.committedOnlyFiles:
      if f.path == path:
        # Committed on the branch, untouched by the session: no hunks of
        # the session's to show.
        return FileDiffView(state: fdFailed, file: f, error: NotInSessionChangesText)
  if at >= 0:
    let f = vm.diff.diff.files[at]
    let answer = vm.diffAnswer.val
    if not answer.isNil and vm.specFileLoad.inFlight:
      # A spec or governance file whose hunks are read with the diff.
      for read in answer.question:
        if read.path == path: return FileDiffView(state: fdLoading, file: f)
    FileDiffView(state: (if f.binary: fdBinary else: fdNotLoaded), file: f)
  else:
    FileDiffView(state: fdFailed, error: "the change does not touch " & path)

proc selectedPosition*(vm: ChangesVM): string =
  ## Tracked: the selected file's `n of m` among the files shown.
  discard vm.revision.val
  let shown = vm.shownFiles
  var at = -1
  for i, f in shown:
    if f.path == vm.selectedFile.val: at = i
  positionText(at, shown.len)

# ---------------------------------------------------------------------------
# The reader's actions
# ---------------------------------------------------------------------------

proc selectTab*(vm: ChangesVM; tab: ReviewTab) =
  ## Shows `tab`; the keyboard's item (`focus`) belongs to the tab it was in
  ## and is cleared when the tab changes.
  vm.tabChosen = true
  if tab != vm.activeTab.val: vm.focus.val = ""
  vm.activeTab.val = tab

proc stepTab*(vm: ChangesVM; delta: int): bool =
  ## The tab `delta` places along the bar (the reviewer's order); false at
  ## either end, where nothing changes.
  let shown = vm.tabs
  var at = -1
  for i, t in shown:
    if t.active: at = i
  let to = at + delta
  if at < 0 or to < 0 or to > shown.high: return false
  vm.selectTab(shown[to].tab)
  true

proc selectMilestone*(vm: ChangesVM; milestoneId: string) =
  ## "" for all milestones.
  vm.milestone.val = milestoneId
  vm.bump()

proc toggleCard*(vm: ChangesVM; key: string) =
  if key in vm.openCards: vm.openCards.excl key else: vm.openCards.incl key
  vm.bumpReader()

proc toggleDiff*(vm: ChangesVM; key: string) =
  ## A card's Summary ⇄ Diff side.
  if key in vm.diffCards: vm.diffCards.excl key else: vm.diffCards.incl key
  vm.bumpReader()

proc setFilter*(vm: ChangesVM; filter: StatusFilter) = vm.filter.val = filter
proc setQuery*(vm: ChangesVM; query: string) = vm.query.val = query

proc selectBase*(vm: ChangesVM; base: string) =
  ## Shows the change against another base; the file list loads again.
  if base == vm.base.val: return
  vm.base.val = base
  vm.fileStates = @[]
  # The spec files read whole are dropped with the old answer (`foldDiff`),
  # as `restart` says.
  # Once loaded, whatever the state: a load still out was asked for the
  # previous base, and inside a batch the state may not be settled yet.
  if untrack(proc(): bool = vm.loaded.val): vm.load()

proc loadFile*(vm: ChangesVM; path: string) =
  ## Loads one file's hunks (a binary file has none to load).
  vm.fetchFile(path)

proc selectFile*(vm: ChangesVM; path: string) =
  ## Selects a file and loads its diff when it is not loaded yet.
  vm.selectedFile.val = path
  if vm.fileDiff(path).state == fdNotLoaded: vm.loadFile(path)

proc stepFile*(vm: ChangesVM; delta: int): bool =
  ## The previous or next file among those shown; false at either end.
  let shown = vm.shownFiles
  var at = -1
  for i, f in shown:
    if f.path == vm.selectedFile.val: at = i
  let to = if at < 0: (if delta > 0: 0 else: shown.high) else: at + delta
  if to < 0 or to > shown.high: return false
  vm.selectFile(shown[to].path)
  true

proc openInEditor*(vm: ChangesVM; path: string) =
  ## Asks the host to open `path` as a unified-diff editor tab.
  vm.editorRequest.val = path
  vm.editorRequests.val = vm.editorRequests.val + 1

# ---------------------------------------------------------------------------
# The keyboard's item
# ---------------------------------------------------------------------------

proc entryKey*(entry: VerificationEntry): string =
  ## What names a Verification entry in the Tests tab (`<milestone>:<test
  ## name>`): `focus`, `toggleEntry` and the presses take it.
  entry.milestoneId & ":" & entry.testName

proc subRowKey*(entry, platform: string): string =
  ## An opened entry's sub-row for the platform key `platform`.
  entry & "@" & platform

proc isOpen*(vm: ChangesVM; key: string): bool

proc focusables*(vm: ChangesVM): seq[string] =
  ## Tracked: what the keyboard moves through in the tab shown, in the
  ## order drawn: the spec cards (Spec Changes), the files (Code), the
  ## Verification entries each followed, when opened, by its platform
  ## sub-rows (Tests); none in Implementation Details, whose rows do not open.
  case vm.activeTab.val
  of rtSpecChanges:
    if vm.notice.len > 0: return
    for c in vm.specCards: result.add c.key
  of rtTests:
    if vm.notice.len > 0: return
    for g in vm.tests:
      for e in g.entries:
        let key = entryKey(e)
        result.add key
        if vm.isOpen(key):
          for offer in vm.feed.offers: result.add subRowKey(key, platformKey(offer.platform))
  of rtCode:
    for f in vm.files: result.add f.file.path
  else: discard

proc stepFocus(vm: ChangesVM; delta: int): bool =
  let items = vm.focusables
  if items.len == 0: return false
  let at = items.find(vm.focus.val)
  let to = if at < 0: (if delta > 0: 0 else: items.high) else: at + delta
  if to < 0 or to > items.high: return false
  vm.focus.val = items[to]
  vm.bumpReader()
  true

proc focusNext*(vm: ChangesVM): bool =
  ## The keyboard moves to the next item (the first when it is on none);
  ## false at the last, where it stays.
  vm.stepFocus(1)

proc focusPrevious*(vm: ChangesVM): bool =
  ## The keyboard moves to the previous item (the last when it is on none);
  ## false at the first, where it stays.
  vm.stepFocus(-1)

proc toggleEntry*(vm: ChangesVM; key: string): bool
proc openTrace*(vm: ChangesVM; key, platform: string; redirected = false): bool

proc splitSubRow(key: string): tuple[entry, platform: string] =
  ## A sub-row's entry and platform key; the platform "" for an entry.
  let at = key.rfind('@')
  if at < 0: (key, "") else: (key[0 ..< at], key[at + 1 .. ^1])

proc toggleFocused*(vm: ChangesVM): bool =
  ## Opens or closes the keyboard's item: a spec card opens or closes; a
  ## file is selected (its diff opens under it) or, selected, unselected;
  ## an entry opens or closes, and on a sub-row its open control is pressed
  ## (Test-Results-Pane §8.4: "Enter is its `⏵`"). False when the keyboard
  ## is on nothing the tab shows, or nothing could be done.
  let key = vm.focus.val
  if key.len == 0 or key notin vm.focusables: return false
  case vm.activeTab.val
  of rtSpecChanges: vm.toggleCard(key)
  of rtCode:
    if vm.selectedFile.val == key:
      vm.selectedFile.val = ""
      vm.bumpReader()
    else: vm.selectFile(key)
  of rtTests:
    let (entry, platform) = splitSubRow(key)
    if platform.len > 0: return vm.openTrace(entry, platform)
    return vm.toggleEntry(entry)
  else: return false
  true

# ---------------------------------------------------------------------------
# The writes
# ---------------------------------------------------------------------------

proc cardOf(vm: ChangesVM; key: string): tuple[found: bool, card: SpecCard] =
  for card in vm.tierCards:
    if card.keyOf == key: return (true, card)
  (false, SpecCard())

proc send(vm: ChangesVM; action: OperatorAction): bool =
  let target = vm
  vm.tracker.submit(vm.source, action, proc(entry: TrackedAction) =
    if entry.status == astConfirmed: target.reloadRecord())

proc approve*(vm: ChangesVM; key: string): bool =
  ## Approves a pending spec change through the feedback request open for
  ## it; false when it has none.
  let c = vm.cardOf(key)
  if not c.found or c.card.tier != stSpec: return false
  let feedbackId = vm.requestFor(c.card.entry)
  if c.card.entry.approval.state != apPending or feedbackId.len == 0: return false
  vm.send(approveSpecChange(vm.scope.taskId, c.card.entry.milestoneId,
                            c.card.entry.spec, feedbackId))

proc openRequestChanges*(vm: ChangesVM; key: string) =
  ## Opens the Request Changes input under a card (closing any other).
  vm.requestCard.val = key
  vm.requestText.val = ""

proc closeRequestChanges*(vm: ChangesVM) =
  vm.requestCard.val = ""
  vm.requestText.val = ""

proc setRequestText*(vm: ChangesVM; text: string) = vm.requestText.val = text

proc submitRequestChanges*(vm: ChangesVM): bool =
  ## Sends the open input's text as a change request on its card; false
  ## with nothing typed or no input open.
  let c = vm.cardOf(vm.requestCard.val)
  if not c.found or vm.requestText.val.strip.len == 0: return false
  let path = if c.card.tier == stSpec: c.card.entry.spec else: c.card.fromDiff.path
  let milestoneId = if c.card.tier == stSpec: c.card.entry.milestoneId else: ""
  vm.send(requestSpecChanges(vm.scope.taskId, milestoneId, path, vm.requestText.val))

proc requestRevert*(vm: ChangesVM; key: string): bool =
  ## Undo / Revert pressed on a spec card: the card waits for the reader's
  ## confirmation (replacing any other card's question) and nothing is sent.
  ## False, and nothing changes, for a card that cannot be reverted (not a
  ## spec card, not listed) or whose last action is still submitting.
  let c = vm.cardOf(key)
  if not c.found or c.card.tier != stSpec: return false
  if vm.tracker.inFlight(vm.actionTarget(c.card.entry.spec)): return false
  vm.revertCard.val = key
  true

proc cancelRevert*(vm: ChangesVM) =
  ## The reader declined: the question goes and nothing is sent.
  vm.revertCard.val = ""

proc confirmRevert*(vm: ChangesVM): bool =
  ## The reader confirmed: sends the revert of the card that asked. False,
  ## and nothing is sent, when no card asks or the card is no longer listed
  ## (the question is dropped either way).
  let key = vm.revertCard.val
  if key.len == 0: return false
  vm.revertCard.val = ""
  let c = vm.cardOf(key)
  if not c.found or c.card.tier != stSpec: return false
  vm.send(revertSpecChange(vm.scope.taskId, c.card.entry.milestoneId, c.card.entry.spec))

proc applyStaged*(vm: ChangesVM; key: string): bool =
  ## Approve & Apply a staged card.
  let c = vm.cardOf(key)
  if not c.found or not c.card.fromDiff.staged: return false
  vm.send(operator_actions.applyStaged(vm.scope.taskId, c.card.fromDiff.path))

proc discardStaged*(vm: ChangesVM; key: string): bool =
  let c = vm.cardOf(key)
  if not c.found or not c.card.fromDiff.staged: return false
  vm.send(operator_actions.discardStaged(vm.scope.taskId, c.card.fromDiff.path))

# ---------------------------------------------------------------------------
# The Tests tab's runs per platform (CTF-P4 step 7a)
# ---------------------------------------------------------------------------

proc entryOf(vm: ChangesVM; key: string): tuple[found: bool, entry: VerificationEntry] =
  for g in testGroups(vm.milestonesInScope):
    for e in g.entries:
      if entryKey(e) == key: return (true, e)
  (false, VerificationEntry())

proc entryTest*(vm: ChangesVM; key: string): JoinedVerification =
  ## Tracked: the catalog test the entry `key` names (its `testId`), or why
  ## none (`reason`): the feed's join. An unknown key joins nothing.
  discard vm.revision.val
  let e = vm.entryOf(key)
  if not e.found: return JoinedVerification(reason: "no entry " & key)
  vm.feed.joined(e.entry)

proc testRunsReady(vm: ChangesVM): bool =
  vm.feed.state.val == asReady

proc testsNotice*(vm: ChangesVM): string =
  ## Tracked: `Test runs unavailable: <reason>` when a read of the test-run
  ## data failed (W10); "" otherwise. The reason is the feed's error when
  ## its platforms or runs read failed, else each platform whose catalog
  ## read failed, `<platform>: <error>`, joined by `; `: one platform's
  ## failure names that platform only, and every platform failing names
  ## each one's reason. A catalog the source does not hold (`missing`) is
  ## not a failure, and the platform keeps its own reasons (W7).
  if vm.feed.state.val == asError:
    return TestRunsUnavailablePrefix & vm.feed.error.val
  var failed: seq[string]
  for c in vm.feed.catalogs:
    if c.loaded and c.error.len > 0:
      failed.add vm.feed.platformLabelOf(platformKey(c.platform)) & ": " & c.error
  if failed.len > 0: TestRunsUnavailablePrefix & failed.join("; ") else: ""

proc unavailableOn(vm: ChangesVM; platform: string): string =
  ## Tracked: `Test runs unavailable: <platform>: <error>` when the catalog
  ## read of the platform key `platform` failed; "" otherwise.
  for c in vm.feed.catalogs:
    if c.loaded and c.error.len > 0 and platformKey(c.platform) == platform:
      return TestRunsUnavailablePrefix & vm.feed.platformLabelOf(platform) & ": " & c.error
  ""

proc retryTestRuns*(vm: ChangesVM) =
  ## Reads the test-run data again (W10's Retry); the change stays shown.
  vm.feed.load()

proc testOf(vm: ChangesVM; key: string): tuple[testId, why: string] =
  ## The entry's test id, or why its cells cannot be pressed. When no
  ## catalog names the test while a catalog read failed, the reason is the
  ## failure: the unread catalog may name it, so "no test in the catalog"
  ## would blame the plan for the read.
  let joined = vm.entryTest(key)
  if joined.testId.len == 0:
    let notice = vm.testsNotice
    if notice.len > 0: return ("", notice)
    return ("", (if joined.reason.len > 0: joined.reason else: NotInCatalogText))
  if not vm.testRunsReady:
    let notice = vm.testsNotice
    return ("", (if notice.len > 0: notice else: TestsLoadingWord))
  (joined.testId, "")

proc refusalOf*(vm: ChangesVM; key, platform: string): string =
  ## Tracked: `Not started: <reason>` for the last press on the sub-row that
  ## was refused (W8); "" otherwise.
  discard vm.readerRevision.val
  let sub = subRowKey(key, platform)
  for (k, why) in vm.refusals:
    if k == sub: return why
  ""

proc canOpenEntry(vm: ChangesVM; key: string): bool =
  vm.testOf(key).testId.len > 0

proc isOpen*(vm: ChangesVM; key: string): bool =
  ## Tracked: the entry's row is opened on its platform sub-rows. An entry
  ## that cannot open (W3, W10) is never open, though the reader's choice is
  ## kept for when it can.
  discard vm.readerRevision.val
  key in vm.openEntries and vm.canOpenEntry(key)

# The tab's rule for each control of a known test on one platform: the
# feed's rule, except that a platform whose catalog read failed gives W10's
# reason for every control that starts a run. The cells, the reads below and
# the presses all decide through these, so a control drawn unavailable never
# acts and one drawn available is never refused.

proc testRunAbsence(vm: ChangesVM; testId, platform: string): string =
  let unavailable = vm.unavailableOn(platform)
  if unavailable.len > 0: unavailable else: vm.feed.runAbsence(testId, platform)

proc testRecordAbsence(vm: ChangesVM; testId, platform: string): string =
  let unavailable = vm.unavailableOn(platform)
  if unavailable.len > 0: unavailable else: vm.feed.recordAbsence(testId, platform)

proc testOpenMode(vm: ChangesVM; testId, platform: string): OpenMode =
  ## Opening a trace already recorded runs nothing and reads no catalog, so
  ## it keeps the feed's answer (never blocked); the recording modes start
  ## a run and take W10's reason.
  result = vm.feed.openMode(testId, platform, vm.shiftHeld.val)
  if result.kind != omOpenExisting:
    let unavailable = vm.unavailableOn(platform)
    if unavailable.len > 0: result.absence = unavailable

proc testOpenTitle(vm: ChangesVM; testId, platform: string): string =
  let unavailable = vm.unavailableOn(platform)
  if unavailable.len > 0 and vm.testOpenMode(testId, platform).kind != omOpenExisting:
    unavailable
  else:
    vm.feed.openTitle(testId, platform, vm.shiftHeld.val, vm.placement.val)

proc runAbsence*(vm: ChangesVM; key, platform: string): string =
  ## Tracked: why Run cannot be pressed on the entry's platform (the feed's
  ## rule, or W10's reason on a platform whose catalog read failed); "" when
  ## it can.
  let t = vm.testOf(key)
  if t.testId.len == 0: t.why else: vm.testRunAbsence(t.testId, platform)

proc canRun*(vm: ChangesVM; key, platform: string): bool =
  vm.runAbsence(key, platform).len == 0

proc recordAbsence*(vm: ChangesVM; key, platform: string): string =
  ## Tracked: why Record cannot be pressed on the entry's platform (the
  ## feed's rule, or W10's reason on a platform whose catalog read failed);
  ## "" when it can.
  let t = vm.testOf(key)
  if t.testId.len == 0: t.why else: vm.testRecordAbsence(t.testId, platform)

proc canRecord*(vm: ChangesVM; key, platform: string): bool =
  vm.recordAbsence(key, platform).len == 0

proc openMode*(vm: ChangesVM; key, platform: string): OpenMode =
  ## Tracked: what the entry's open control does on the platform now (the
  ## feed's rule, with Shift as the host reports it). On a platform whose
  ## catalog read failed, a recording mode gives W10's reason; opening a
  ## trace already recorded stays available.
  let t = vm.testOf(key)
  if t.testId.len == 0: OpenMode(kind: omRecordAndOpen, absence: t.why)
  else: vm.testOpenMode(t.testId, platform)

proc openTitle*(vm: ChangesVM; key, platform: string): string =
  ## Tracked: the open control's title (L11; the feed's sentence, or W10's
  ## reason where the control would record on a platform whose catalog read
  ## failed).
  let t = vm.testOf(key)
  if t.testId.len == 0: t.why else: vm.testOpenTitle(t.testId, platform)

proc testCells*(vm: ChangesVM; key: string): seq[ChangesTestCell] =
  ## Tracked: the entry's cells, one per offered platform in the offer's
  ## order (W1, W4); none for an entry the catalog does not know (W3) or
  ## while the test-run data is not ready (W10). A platform whose catalog
  ## read failed keeps its cell, marked `unavailable` with that reason on
  ## Run, Record and a recording open control (opening a recorded trace
  ## stays available); the other platforms' cells are as usual.
  discard vm.readerRevision.val
  discard vm.tracker.revision.val
  let t = vm.testOf(key)
  if t.testId.len == 0: return
  let focus = vm.focus.val
  for cell in vm.feed.cellsFor(t.testId):
    var v = ChangesTestCell(cell: cell, platform: cell.platform,
                            label: vm.feed.platformLabelOf(cell.platform),
                            statusWord: statusWord(cell.status),
                            durationText: cellDurationText(cell),
                            runAbsence: vm.testRunAbsence(t.testId, cell.platform),
                            recordAbsence: vm.testRecordAbsence(t.testId, cell.platform),
                            recordWaiting: vm.feed.recordWaiting(t.testId, cell.platform),
                            open: vm.testOpenMode(t.testId, cell.platform),
                            openTitle: vm.testOpenTitle(t.testId, cell.platform),
                            refusal: vm.refusalOf(key, cell.platform),
                            focused: focus == subRowKey(key, cell.platform))
    case cell.recording
    of recRecording: v.recordingWord = RecordingWord
    of recDiscarded: v.recordingWord = RecordingDiscardedText
    else: discard
    if cell.status in {tsQueued, tsRunning}: v.cancelTitle = CancelInTestsPanelText
    v.unavailable = vm.unavailableOn(cell.platform)
    if v.unavailable.len > 0: v.recordWaiting = false
    result.add v

proc toggleEntry*(vm: ChangesVM; key: string): bool =
  ## Opens or closes the entry's row on its platform sub-rows; false, and
  ## nothing changes, for an entry that cannot open (W3, W10).
  if not vm.canOpenEntry(key): return false
  if key in vm.openEntries: vm.openEntries.excl key else: vm.openEntries.incl key
  vm.bumpReader()
  true

proc setRefusal(vm: ChangesVM; sub, why: string) =
  var kept: seq[(string, string)]
  for (k, w) in vm.refusals:
    if k != sub: kept.add (k, w)
  if why.len > 0: kept.add (sub, why)
  vm.refusals = kept
  vm.bumpReader()

proc sendStart(vm: ChangesVM; key, platform: string; action: OperatorAction): bool =
  ## Sends a start through the feed (the shared tracker); a refusal is
  ## written on the sub-row it was pressed on.
  let sub = subRowKey(key, platform)
  vm.setRefusal(sub, "")
  let target = vm
  vm.feed.submit(action, proc(entry: TrackedAction) =
    if target.isDisposed: return
    if entry.status == astFailed:
      target.setRefusal(sub, NotStartedPrefix & entry.reason))

proc runTest*(vm: ChangesVM; key, platform: string): bool =
  ## Run: the entry's test on one platform (`record=none`, certified results
  ## reused). False, and nothing is sent, when Run cannot be pressed there.
  let t = vm.testOf(key)
  if t.testId.len == 0 or vm.testRunAbsence(t.testId, platform).len > 0: return false
  vm.sendStart(key, platform, vm.feed.runRequest([t.testId], [platform]))

proc recordTest*(vm: ChangesVM; key, platform: string): bool =
  ## Record: the entry's test on one platform (`record=all`, `reuse=never`).
  ## False, and nothing is sent, when Record cannot be pressed there.
  let t = vm.testOf(key)
  if t.testId.len == 0 or vm.testRecordAbsence(t.testId, platform).len > 0: return false
  vm.sendStart(key, platform, vm.feed.recordRequest([t.testId], [platform]))

proc publishTrace(vm: ChangesVM; testId, platform: string; cell: TestCell;
                  redirected = false) =
  var ctx = vm.placement.val
  if redirected: ctx.modifierHeld = not ctx.modifierHeld
  vm.requestedTrace.val = TraceRequest(reference: traceReferenceOf(cell.trace, vm.serverOrigin),
                                       testId: testId, platform: platform,
                                       destination: ctx.destinationOf(false))
  vm.traceRequests.val = vm.traceRequests.val + 1

proc openTrace*(vm: ChangesVM; key, platform: string; redirected = false): bool =
  ## The sub-row's open control (W6). A recorded trace asks the host to open
  ## it (`requestedTrace`) and runs nothing; with none, or with Shift held,
  ## it starts a recorded run of the test on the platform and asks the host
  ## once the new trace is created. `redirected` flips where it opens.
  let t = vm.testOf(key)
  if t.testId.len == 0: return false
  let mode = vm.testOpenMode(t.testId, platform)
  if mode.absence.len > 0: return false
  let cell = vm.feed.cellOf(t.testId, platform)
  if mode.kind == omOpenExisting:
    vm.publishTrace(t.testId, platform, cell, redirected)
    return true
  if not vm.sendStart(key, platform, vm.feed.recordRequest([t.testId], [platform])):
    return false
  vm.pendingOpens.add PendingTraceOpen(testId: t.testId, platform: platform,
                                       traceBefore: cell.trace)
  vm.checkPendingOpens()
  true

proc checkPendingOpens(vm: ChangesVM) =
  ## An open waiting for its recording: once the trace is created the host
  ## is asked to open it; a recording not kept ends the wait.
  if vm.pendingOpens.len == 0: return
  var kept: seq[PendingTraceOpen]
  for p in vm.pendingOpens:
    case vm.feed.openOutcome(p.testId, p.platform, p.traceBefore)
    of ooCreated: vm.publishTrace(p.testId, p.platform, vm.feed.cellOf(p.testId, p.platform))
    of ooDiscarded: discard
    of ooWaiting: kept.add p
  vm.pendingOpens = kept

proc waitingToOpen*(vm: ChangesVM): int =
  ## How many opens wait for their recording.
  vm.pendingOpens.len

proc selectTestRequest*(testId: string): TestsRequest =
  ## A request to show the Tests panel with the catalog test `testId`
  ## selected. Raises `ValueError` for an empty id: "nothing selected" is
  ## `showTestsPanelRequest`, never an empty id.
  if testId.len == 0:
    raise newException(ValueError, "a request to select a test needs its id")
  TestsRequest(kind: tqSelectTest, testId: testId)

proc showTestsPanelRequest*(): TestsRequest =
  ## A request to show the Tests panel with nothing selected.
  TestsRequest(kind: tqShowPanel)

proc kind*(request: TestsRequest): TestsRequestKind =
  ## What the request asks for.
  request.kind

proc testId*(request: TestsRequest): string =
  ## The catalog test a `tqSelectTest` request selects. The other kinds
  ## carry none (read `kind` first; their id is empty and means nothing).
  request.testId

proc publishTestsRequest(vm: ChangesVM; request: TestsRequest) =
  ## One batch: an effect over the request and one over its counter each
  ## run once, and never see the new request with the old count.
  let v = vm
  batch proc() =
    v.testsRequest.val = request
    v.testsRequests.val = v.testsRequests.val + 1

proc testsLink*(vm: ChangesVM; key: string): TestsRequest =
  ## Tracked: what the entry's link to Test Results asks for, and so which
  ## press it is and how a view titles it:
  ## - `tqSelectTest` with the catalog test when a catalog that answered
  ##   names it (`openInTests`; the host's own words in its tooltip). That
  ##   holds after a failed runs read, and after a failed catalog read on a
  ##   platform while another platform's catalog names the test;
  ## - `tqShowPanel` when none does (`showTestsPanel`; titled
  ##   `ShowTestsPanelTitle`): an entry the catalog does not know, a failed
  ##   platforms read, every catalog read failed, or the catalogs still
  ##   loading. The link does not wait: once the catalog answers, the same
  ##   link is `tqSelectTest`;
  ## - `tqNone` for a key the tab does not list (yet: the read is tracked,
  ##   so it moves when the record that lists the key loads); no link.
  discard vm.revision.val
  if not vm.entryOf(key).found: return TestsRequest(kind: tqNone)
  let joined = vm.entryTest(key)
  if joined.testId.len > 0: selectTestRequest(joined.testId)
  else: showTestsPanelRequest()

proc openInTests*(vm: ChangesVM; key: string): bool =
  ## Open in Test Results (W2): asks the host to show the Tests panel with
  ## the entry's test selected; false for an entry whose catalog test is
  ## unknown (that link is `showTestsPanel`).
  let joined = vm.entryTest(key)
  if joined.testId.len == 0: return false
  vm.publishTestsRequest(selectTestRequest(joined.testId))
  true

proc showTestsPanel*(vm: ChangesVM; key: string): bool =
  ## The link of an entry no answered catalog names (`testsLink` is
  ## `tqShowPanel`, the catalogs still loading included): asks the
  ## host to show the Tests panel with nothing selected. False for a key the
  ## tab does not list, and for an entry whose test is known, which the link
  ## selects (`openInTests`).
  if vm.testsLink(key).kind != tqShowPanel: return false
  vm.publishTestsRequest(showTestsPanelRequest())
  true

proc focusedSubRow(vm: ChangesVM): tuple[entry, platform: string] =
  ## The keyboard's sub-row in the Tests tab; a blank platform when it is on
  ## none.
  if vm.activeTab.val != rtTests: return ("", "")
  let key = vm.focus.val
  if key notin vm.focusables: return ("", "")
  splitSubRow(key)

proc runFocused*(vm: ChangesVM): bool =
  ## `r` (W11): Run on the keyboard's sub-row; false elsewhere.
  let (entry, platform) = vm.focusedSubRow
  platform.len > 0 and vm.runTest(entry, platform)

proc recordFocused*(vm: ChangesVM): bool =
  ## `R` (W11): Record on the keyboard's sub-row; false elsewhere.
  let (entry, platform) = vm.focusedSubRow
  platform.len > 0 and vm.recordTest(entry, platform)

proc openFocused*(vm: ChangesVM; redirected = false): bool =
  ## `Ctrl+Enter` (W11, `redirected`): the keyboard's sub-row's open
  ## control, opening where the modifier sends it; false elsewhere.
  let (entry, platform) = vm.focusedSubRow
  platform.len > 0 and vm.openTrace(entry, platform, redirected)
