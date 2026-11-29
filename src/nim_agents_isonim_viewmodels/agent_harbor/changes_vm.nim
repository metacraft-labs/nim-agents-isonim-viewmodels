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
## ready when all have answered. Each read is an IsoNim async value over the
## seam (`source_loads.nim`), so an answer for a replaced load, or one that
## comes after the panel was disposed, moves nothing, and `state` and
## `error` are derived from them. A failed record read is the panel's
## error; a failed diff read leaves the record readable and the Code tab
## saying `No diff data`. A task with no plan (`TaskReview.hasPlan` false,
## or a record the source does not hold) shows only Spec Changes, read from
## the diff, and Code. A file's hunks load when the reader opens it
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

import std/[sets, strutils]
import isonim/core/[signals, owner, computation]
from isonim/core/batch import untrack
import isonim/viewmodel
import nim_agents/agent_harbor/operator_actions
import ./data_source
import ./action_tracker
import ./source_loads

export data_source, action_tracker, viewmodel, signals

const
  ChangesPanelTitle* = "Changes"
  ChangesLoadingNotice* = "Loading changes\xE2\x80\xA6"
  ChangesErrorTitle* = "Could not load the changes"
  ApprovalNotRecordedText* = "approval not recorded"

type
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

  FileDiffView* = object
    state*: FileDiffState
    file*: ChangedFile
    error*: string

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
      ## shows the record and `No diff data`), not the panel's failure.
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
    fileStates: seq[(string, FileDiffView)]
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
      ## read (derived from the loads).
    error*: Memo[string]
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
      ## Spec Changes, a file's path in Code ("" for none). The reader's,
      ## kept on `restart`; changing the tab clears it.

proc foldRecord(vm: ChangesVM; review: TaskReview)
proc foldDiff(vm: ChangesVM; answer: DataResult[SessionDiff])
proc foldFile(vm: ChangesVM; files: seq[ChangedFile]; chunk: FanOutChunk[ChangedFile])
proc settleLoad(vm: ChangesVM)

proc newChangesVM*(source: AgentHarborDataSource; scope: ReviewScope;
                   tracker: ActionTracker = nil): ChangesVM =
  ## The change of `scope` (a task's plan and a session's diff) over
  ## `source`; nothing loads until `load`.
  withViewModel proc(dispose: proc()): ChangesVM =
    let vm = ChangesVM(source: source, scope: scope,
              tracker: (if tracker.isNil: newActionTracker() else: tracker),
              loaded: createSignal(false),
              diffAnswer: createSignal(SourceAnswer[seq[ChangedFile]](nil)),
              openCards: initHashSet[string](), diffCards: initHashSet[string](),
              revision: createSignal(0), readerRevision: createSignal(0),
              readiness: newReadinessMarks("agent-harbor:"),
              activeTab: createSignal(rtSpecChanges), milestone: createSignal(""),
              filter: createSignal(sfAll), query: createSignal(""),
              base: createSignal(MergeBase), selectedFile: createSignal(""),
              requestCard: createSignal(""), requestText: createSignal(""),
              revertCard: createSignal(""),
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
        vm.source.loadFileDiff(vm.scope.sessionId, vm.base.val, f.path, done),
      proc(files: seq[ChangedFile]; chunk: FanOutChunk[ChangedFile]) =
        vm.foldFile(files, chunk),
      proc(_: seq[ChangedFile]) = vm.settleLoad(),
      marks = vm.readiness, element = "changes-spec-files")
    let recordLoad = vm.recordLoad
    let diffLoad = vm.diffLoad
    let specFileLoad = vm.specFileLoad
    vm.state = createMemo(proc(): AsyncState =
      let record = asyncStateOf(recordLoad.status)
      let diff = asyncStateOf(diffLoad.status)
      if record == asError: asError
      elif record == asIdle: asIdle
      elif record != asReady or diff != asReady: asLoading
      elif diffAnswer.val.isNil: asReady   # the diff could not be read
      elif specFileLoad.done: asReady
      else: asLoading)
    vm.error = createMemo(proc(): string = recordLoad.error)
    vm

proc tracker*(vm: ChangesVM): ActionTracker = vm.tracker

proc bump(vm: ChangesVM) =
  vm.revision.val = vm.revision.val + 1

proc bumpReader(vm: ChangesVM) =
  vm.readerRevision.val = vm.readerRevision.val + 1

# ---------------------------------------------------------------------------
# What is in scope
# ---------------------------------------------------------------------------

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

proc tierCards(vm: ChangesVM): seq[SpecCard] =
  specCards(vm.milestonesInScope, vm.reviewDiff, hasPlan = vm.review.hasPlan,
            staged = vm.review.record.stagedCards)

proc tabList(vm: ChangesVM): seq[ReviewTab] =
  tabsOf(vm.recordLoaded and vm.review.hasPlan)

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
  else: FileDiffView(state: fdFailed, file: f, error: answer.error)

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

proc foldRecord(vm: ChangesVM; review: TaskReview) =
  vm.review = review
  vm.recordLoaded = true
  vm.settleLoad()

proc foldDiff(vm: ChangesVM; answer: DataResult[SessionDiff]) =
  ## The diff's file list; its spec and governance files without hunks are
  ## read next (`specFileLoad`), for this answer.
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
  # The diff's answer is withdrawn until this load's: the spec files and the
  # files the reader opened still out for it now write nothing (a file
  # still loading is asked again for the new answer, `foldDiff`).
  vm.diffAnswer.val = nil
  if untrack(proc(): bool = vm.loaded.val):
    vm.recordLoad.refresh(pending = true)
    vm.diffLoad.refresh(pending = true)
  else:
    vm.loaded.val = true

proc restart*(vm: ChangesVM) =
  ## Starts over: what the data put in is dropped and loads again; what the
  ## reader set is kept (a card, a file or a milestone that no longer exists
  ## is simply not shown).
  vm.review = TaskReview()
  vm.recordLoaded = false
  vm.diff = SessionDiff()
  vm.diffOk = false
  vm.diffError = ""
  vm.fileStates = @[]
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
      if vm.countOf(rtTests) == 0: NoTestsText else: ""
    of rtImplementation:
      if vm.countOf(rtImplementation) == 0: NoImplementationDetailsText else: ""
    of rtCode:
      if not vm.diffOk: NoDiffDataText
      elif vm.diff.diff.files.len == 0: NoChangesText
      else: ""
  else: ""

proc tabs*(vm: ChangesVM): seq[ChangesTabView] =
  ## Tracked: the tab bar, in the reviewer's order, each with its count.
  discard vm.revision.val
  let active = vm.activeTab.val
  for t in vm.tabList:
    let n = vm.countOf(t)
    result.add ChangesTabView(tab: t, label: tabLabel(t), compactLabel: tabLabel(t, true),
                              count: n, empty: n == 0, active: t == active)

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
  filterFiles(orderKeyFilesFirst(vm.diff.diff.files, keys), vm.filter.val, vm.query.val)

proc files*(vm: ChangesVM): seq[FileRow] =
  ## Tracked: the Code tab's rows: key source files first, then the diff's
  ## order, through the filter and the search.
  discard vm.revision.val
  let keys = keySourcePaths(vm.milestonesInScope)
  let selected = vm.selectedFile.val
  let focus = vm.focus.val
  for f in vm.shownFiles:
    result.add FileRow(file: f, key: f.isKeyFile(keys), counts: countsText(f.added, f.removed),
                       selected: f.path == selected, focused: f.path == focus)

proc filesNotice*(vm: ChangesVM): string =
  ## Tracked: `No files match the current filters` when the filter hides
  ## every file of a change that has some.
  discard vm.revision.val
  if vm.diffOk and vm.diff.diff.files.len > 0 and vm.shownFiles.len == 0:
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

proc focusables*(vm: ChangesVM): seq[string] =
  ## Tracked: what the keyboard moves through in the tab shown, in the
  ## order drawn: the spec cards (Spec Changes), the files (Code); none in
  ## Tests and Implementation Details, whose rows do not open.
  case vm.activeTab.val
  of rtSpecChanges:
    if vm.notice.len > 0: return
    for c in vm.specCards: result.add c.key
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

proc toggleFocused*(vm: ChangesVM): bool =
  ## Opens or closes the keyboard's item: a spec card opens or closes; a
  ## file is selected (its diff opens under it) or, selected, unselected.
  ## False when the keyboard is on nothing the tab shows.
  let key = vm.focus.val
  if key.len == 0 or key notin vm.focusables: return false
  case vm.activeTab.val
  of rtSpecChanges: vm.toggleCard(key)
  of rtCode:
    if vm.selectedFile.val == key:
      vm.selectedFile.val = ""
      vm.bumpReader()
    else: vm.selectFile(key)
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
