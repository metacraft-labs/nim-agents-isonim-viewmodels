## `InitiativesVM`: the running initiatives (plans) a server knows and the
## sessions behind each -- the data of an Initiatives panel, a TREE pattern
## (one row per initiative, its sessions under it as a node that folds and
## shows its first few sessions until it is expanded). Selecting an initiative
## names it to the host (`selectedId`), which focuses its session tabs
## (`SessionTabStripVM.focusInitiative`) and shows its progress
## (`InitiativeProgressVM`).
##
## Reads through the data-source seam: `loadInitiatives` (the proposed
## `GET /api/v1/initiatives`) and `loadFleet`, whose sessions give each
## initiative's sessions their states. An initiative whose sessions the
## listing does not hold still shows, with the count it names.
##
## Progress events reach it through the seam too: `load` subscribes to the
## source's progress events (`subscribeProgress`, through a `ProgressFeed`),
## so a source that sends one moves the rows with no host call; disposing the
## viewmodel unsubscribes it. `progressState` / `progressError` report the
## feed (an error when the source does not provide the events).
##
## The sessions under each initiative follow the source the same way: `load`
## also subscribes to its fleet frames (`subscribeFleetFrames`: a session
## changes state, starts or stops waiting, ends, goes away), resumes
## (`subscribeResumes`) and resets (`subscribeResets`: the panel starts over,
## `restart`). An initiative lists the sessions its entry names
## (`Initiative.sessionIds`) and every session the listing holds for it
## (`FleetSession.planId`): a session launched for it after the load joins
## its row with the frame that introduces it, no reload. `feeds` reports
## every subscription.
##
## Both loads are async values (`source_loads.nim`): `state` and `error`
## are derived from the initiatives' load, a reload's answers replace older
## ones still out, and an answer that comes after the panel was disposed
## moves nothing. `readiness` records when each load's answer is shown
## (elements `initiatives` and `initiative-sessions`), per `load`.
##
## **A viewmodel that composes the panel reads its listing** instead of
## loading the listing again over the same source (the control center's
## waiting list does): `sessions` and `sessionsNowMs` are the listing's
## sessions as folded so far and the time they are aged against, and
## `sessionsRevision` moves whenever they change (an answer, a frame, a
## resume, a restart), never for a plans answer, a progress event, a fold
## or a selection. `markSessionsShown` names a readiness element of the
## composing viewmodel's own, recorded with each listing answer the panel
## shows and started again with each of its loads. So one load asks the
## source once, one subscription follows its frames, and a frame folds into
## one set of sessions that both read.
##
## **The listing is a `FleetListing`** (`fleet_listing.nim`): the panel made
## over a source makes its own, in its own root, and ends it with itself;
## made over a listing (`newInitiativesVM(listing)`), it reads the one a host
## made for every surface it composes over that source (the tab strips, the
## fleet list), and leaves it to the host. Either way the listing loads the
## sessions, follows their frames, resumes and resets, and hands each to the
## panel, which folds them into its own sessions; `feeds.frames`,
## `feeds.resumes` and `feeds.resets` are the listing's.

import std/strutils
import isonim/core/[signals, computation, owner, batch]
import isonim/viewmodel
import ./data_source
import ./progress_feed
import ./source_feed
import ./source_loads
import ./session_items
import ./fleet_listing

export data_source, progress_feed, session_items, viewmodel, signals, computation,
  fleet_listing

type
  InitiativeRow* = object
    id*: string
    title*: string
    repository*: string
    manager*: string
    currentMilestone*: string     ## `RC-M2: Core change` (id and title), "" when none
    progressText*: string         ## `3/19 · 16%`
    progressLong*: string         ## `3 of 19 milestones · 16%`, for a tooltip
    state*: InitiativeState       ## its state at a glance, from its sessions
    pie*: ProgressPie
      ## Its state and its milestones in one indicator (`progress_pie`).
    progressPercent*: int
    statusCounts*: array[MilestoneStatusClass, int]
    sessions*: seq[SessionItem]   ## in launch order
    sessionCounts*: array[SessionAttention, int]
    missingSessions*: int         ## named by the initiative, absent from the listing
    selected*: bool
    folded*: bool                 ## the node hides its sessions
    expanded*: bool               ## the node shows all its sessions, not the first few

  InitiativesVM* = ref object of ViewModel
    source: AgentHarborDataSource
    initiatives: seq[Initiative]
    directory: SessionDirectory
      ## The listing's sessions, following the source's frames.
    nowMs: int64
    policy*: SessionPolicy
    revision*: Signal[int]
    state*: Memo[AsyncState]
      ## The initiatives' load: `asIdle` before `load`, `asLoading` while it
      ## is out (a reload too), `asReady`, `asError` with `error`. The
      ## listing's load has no state of its own: a failure leaves the
      ## sessions as counts only.
    error*: Memo[string]
    selectedId*: Signal[string]
    folded: seq[string]
    expanded: seq[string]
    loaded: Signal[bool]
      ## True from the first `load`: the initiatives' question is asked.
    fleet: FleetListing
      ## The listing the sessions come from: the panel's own, or a host's.
    reader: ListingReader
      ## The panel as one of the listing's readers.
    plans: AsyncValue[seq[Initiative]]
    readiness*: ReadinessMarks
      ## Per `load`: `initiatives` (the rows) and `initiative-sessions`
      ## (their sessions) are shown.
    sessionsRevision*: Signal[int]
      ## Moves whenever the listing's sessions change (`sessions`); `revision`
      ## moves then too, and also for everything else the rows show.
    sessionMarks: seq[tuple[marks: ReadinessMarks, element: string]]
      ## Composing viewmodels' elements, recorded with each listing answer
      ## shown (`markSessionsShown`).
    feeds: SourceFeeds
      ## The listing's frames, resumes and resets, and the panel's own
      ## progress feed (`readerFeeds`).
    progressState*: Signal[AsyncState]
      ## The progress feed: `asIdle` before `load`, `asReady` while subscribed,
      ## `asError` when the source does not provide progress events.
    progressError*: Signal[string]

proc sessionsChanged(vm: InitiativesVM) =
  ## The listing's sessions changed: the rows and every reader of `sessions`
  ## follow.
  vm.sessionsRevision.val = vm.sessionsRevision.val + 1
  vm.revision.val = vm.revision.val + 1

proc applyFleetFrame*(vm: InitiativesVM; frame: FleetFrame): bool
proc resume*(vm: InitiativesVM; event: ResumeEvent): bool
proc startOver(vm: InitiativesVM)
proc loadOwn(vm: InitiativesVM)

proc listingReaderOf(vm: InitiativesVM): ListingReader =
  ## The panel as a reader of its listing. A procedure of its own, so the
  ## hooks' closures hold the panel and nothing else of its constructor.
  let target = vm
  newListingReader(
    answered = proc(snapshot: FleetSnapshot) =
      target.directory = initSessionDirectory(snapshot.sessions)
      target.nowMs = snapshot.capturedAtMs
      target.sessionsChanged()
      # Shown in the same step for every viewmodel that composes the
      # panel and reads these sessions.
      for (marks, element) in target.sessionMarks:
        marks.markComplete(element),
    failed = nil,   # a listing failure leaves the sessions as counts only
    frame = proc(frame: FleetFrame): bool = target.applyFleetFrame(frame),
    resumed = proc(event: ResumeEvent): bool = target.resume(event),
    reset = proc() =
      target.startOver()
      target.loadOwn(),
    marks = vm.readiness, element = "initiative-sessions")

proc buildInitiativesVM(source: AgentHarborDataSource; given: FleetListing;
                        policy: SessionPolicy): InitiativesVM =
  withViewModel proc(dispose: proc()): InitiativesVM =
    # Over a source, the panel's own listing, made in its root so it ends
    # with the panel; over a listing, the host's, which it never ends.
    let fleet = if given.isNil: newFleetListing(source) else: given
    let own = newSourceFeeds()
    let feeds = fleet.readerFeeds(own)
    let vm = InitiativesVM(source: fleet.source, policy: policy, fleet: fleet,
                           directory: initSessionDirectory(),
                           revision: createSignal(0),
                           sessionsRevision: createSignal(0),
                           selectedId: createSignal(""),
                           loaded: createSignal(false),
                           readiness: newReadinessMarks("agent-harbor:"),
                           feeds: feeds, progressState: feeds.progress.state,
                           progressError: feeds.progress.error)
    vm.reader = vm.listingReaderOf()
    let reader = vm.reader
    # Disposing the viewmodel's root unsubscribes it from its source and
    # takes it off its listing's readers; the listing goes on for the others.
    onCleanup proc() =
      own.close()
      fleet.leave(reader)
    let target = vm
    proc asked(): Option[AgentHarborDataSource] =
      if target.loaded.val: some(target.source) else: none(AgentHarborDataSource)
    vm.plans = createSourceLoad[AgentHarborDataSource, seq[Initiative]](
      asked,
      proc(source: AgentHarborDataSource; done: InitiativesCallback) =
        source.loadInitiatives(done),
      proc(source: AgentHarborDataSource; initiatives: seq[Initiative]) =
        # The answer becomes the panel's own copy, which progress events
        # then move; the next answer replaces it.
        target.initiatives = initiatives
        target.revision.val = target.revision.val + 1,
      vm.readiness, "initiatives")
    let plans = vm.plans
    vm.state = createMemo(proc(): AsyncState = asyncStateOf(plans.status))
    vm.error = createMemo(proc(): string = plans.error)
    vm

proc newInitiativesVM*(source: AgentHarborDataSource;
                       policy = tabStripSessionPolicy()): InitiativesVM =
  ## The panel over `source`, with a listing of its own that ends with it.
  ## Nothing loads until `load`.
  buildInitiativesVM(source, nil, policy)

proc newInitiativesVM*(listing: FleetListing;
                       policy = tabStripSessionPolicy()): InitiativesVM =
  ## The panel over a host's `listing` (and its source), shared with the
  ## other surfaces the host composes over it; the host ends the listing.
  ## Nothing loads until `load`.
  buildInitiativesVM(listing.source, listing, policy)

proc listing*(vm: InitiativesVM): FleetListing =
  ## The listing the panel's sessions come from.
  vm.fleet

proc sourceLabel*(vm: InitiativesVM): string =
  if vm.source.isNil: "" else: vm.source.label

proc applyProgress*(vm: InitiativesVM; event: ProgressEvent): bool =
  ## A progress event, as the source's subscription delivers it. True when
  ## it changed an initiative; one for an unknown initiative or milestone, or
  ## one that repeats a status, changes nothing and moves no signal.
  if vm.initiatives.applyProgressEvent(event):
    vm.revision.val = vm.revision.val + 1
    return true
  false

proc lateProgressEvents*(vm: InitiativesVM): int =
  ## Progress events a source delivered after the viewmodel unsubscribed
  ## (disposed or reloaded); none of them moved it.
  vm.feeds.progress.lateEvents

proc feeds*(vm: InitiativesVM): SourceFeeds =
  ## The panel's subscriptions to its source (`frames`, `resumes`,
  ## `progress`, `resets`).
  vm.feeds

proc applyFleetFrame*(vm: InitiativesVM; frame: FleetFrame): bool =
  ## A fleet frame from the source, folded into the sessions the panel
  ## holds. True when it changed them.
  if not vm.directory.followFrame(vm.nowMs, frame): return false
  vm.sessionsChanged()
  true

proc resume*(vm: InitiativesVM; event: ResumeEvent): bool =
  ## The operator's input reached a waiting session (nim-agents'
  ## `resumeSession`). True when that changed it.
  if not vm.directory.resumeSession(event.sessionId, event.atMs): return false
  vm.nowMs = max(vm.nowMs, event.atMs)
  vm.sessionsChanged()
  true

proc sessions*(vm: InitiativesVM): seq[FleetSession] =
  ## Tracked: the listing's sessions as folded so far (its answer, then the
  ## source's frames and resumes), for a viewmodel that composes the panel
  ## and shows them another way. Empty before the listing answers.
  discard vm.sessionsRevision.val
  vm.directory.sessions

proc sessionsNowMs*(vm: InitiativesVM): int64 =
  ## Tracked: the time `sessions` are aged against: the listing's capture
  ## time, moved forward by resumes; 0 before the listing answers.
  discard vm.sessionsRevision.val
  vm.nowMs

proc markSessionsShown*(vm: InitiativesVM; marks: ReadinessMarks; element: string) =
  ## Records `element` in `marks` (first and complete) with each listing
  ## answer the panel shows, as the panel records `initiative-sessions`:
  ## for a composing viewmodel whose element shows these sessions. The
  ## panel starts `marks`' loads with its own (`beginLoad`, on each `load`,
  ## a restart's too), so they follow the listing's loads.
  vm.sessionMarks.add (marks: marks, element: element)

proc restart*(vm: InitiativesVM)

proc beginOwn(vm: InitiativesVM) =
  ## Starts the readiness marks (with those of `markSessionsShown`) and
  ## subscribes to the progress events, replacing an earlier subscription,
  ## so no event falls between the answer and the subscription.
  vm.readiness.beginLoad()
  for shown in vm.sessionMarks:
    if shown.marks != vm.readiness: shown.marks.beginLoad()
  let target = vm
  vm.feeds.progress.openProgress(vm.source, proc(event: ProgressEvent): bool =
    target.applyProgress(event))

proc askPlans(vm: InitiativesVM) =
  if untrack(proc(): bool = vm.loaded.val):
    vm.plans.refresh(pending = true)
  else:
    vm.loaded.val = true

proc loadOwn(vm: InitiativesVM) =
  ## Everything a load does but the listing's part (after a source's reset,
  ## the listing asks once for all its readers).
  vm.beginOwn()
  vm.askPlans()

proc load*(vm: InitiativesVM) =
  ## Ready once the initiatives answer; the sessions fill in when the listing
  ## answers (a listing failure leaves the sessions as counts only). The
  ## listing's part first, as the panel always asked: its first load joins
  ## the listing's latest answer or load, a later one asks again (see
  ## `fleet_listing.nim`). A load while one is out replaces it, and starts
  ## its readiness marks again (with those of `markSessionsShown`).
  vm.beginOwn()
  vm.fleet.join(vm.reader)
  vm.askPlans()

proc progressText*(progress: MilestoneFileProgress): string =
  let s = progress.summary
  $s.completedMilestones & " of " & $s.totalMilestones &
    (if s.totalMilestones == 1: " milestone" else: " milestones") &
    " \xC2\xB7 " & $s.progressPercent & "%"

proc currentMilestoneText*(progress: MilestoneFileProgress): string =
  if progress.currentMilestone.len == 0: ""
  elif progress.summary.currentMilestoneTitle.len > 0:
    progress.currentMilestone & ": " & progress.summary.currentMilestoneTitle
  else: progress.currentMilestone

proc rowOf(vm: InitiativesVM; initiative: Initiative; selected: string): InitiativeRow =
  result = InitiativeRow(
    id: initiative.id, title: initiative.title,
    repository: initiative.repository, manager: initiative.manager,
    currentMilestone: currentMilestoneText(initiative.progress),
    progressText: $initiative.progress.summary.completedMilestones & "/" &
      $initiative.progress.summary.totalMilestones & " \xC2\xB7 " &
      $initiative.progress.summary.progressPercent & "%",
    progressLong: progressText(initiative.progress),
    progressPercent: initiative.progress.summary.progressPercent,
    statusCounts: statusCounts(initiative.progress),
    selected: initiative.id == selected,
    folded: initiative.id in vm.folded,
    expanded: initiative.id in vm.expanded)
  proc listed(row: var InitiativeRow; session: FleetSession) =
    var item = sessionItemOf(session, vm.nowMs, vm.policy)
    if item.initiativeTitle.len == 0: item.initiativeTitle = initiative.title
    inc row.sessionCounts[item.attention]
    row.sessions.add item
  for id in initiative.sessionIds:
    let at = vm.directory.find(id)
    if at >= 0: result.listed(vm.directory.sessions[at])
    else: inc result.missingSessions
  # A session launched for the initiative after its entry is read joins the
  # row as soon as the listing holds it: the fleet frame that introduces it
  # names the initiative (`planId`), as the tab strips group it, so the row,
  # its counts and its state follow it with no reload of the initiatives.
  for session in vm.directory.sessions:
    if session.planId == initiative.id and session.id notin initiative.sessionIds:
      result.listed(session)
  # The sessions that need the reader first (needs input, idle, running,
  # queued, failed, ended), launch order within each.
  var ordered: seq[SessionItem]
  for a in SessionAttention:
    for item in result.sessions:
      if item.attention == a: ordered.add item
  result.sessions = ordered
  var attentions: seq[SessionAttention]
  for item in result.sessions: attentions.add item.attention
  let s = initiative.progress.summary
  result.state = initiativeStateOf(attentions, result.statusCounts[mscBlocked],
                                   planDone(s.completedMilestones, s.totalMilestones))
  result.pie = pieOf(result.state, s)

proc rows*(vm: InitiativesVM): seq[InitiativeRow] =
  ## Tracked: the initiatives that need the reader first -- by their state
  ## (needs input, blocked, working, idle, ended), the server's order within
  ## a state -- and within one, its sessions needing the reader first.
  discard vm.revision.val
  let selected = vm.selectedId.val
  var all: seq[InitiativeRow]
  for initiative in vm.initiatives:
    all.add vm.rowOf(initiative, selected)
  for state in InitiativeState:
    for row in all:
      if row.state == state: result.add row

proc initiative*(vm: InitiativesVM; id: string): Initiative =
  discard vm.revision.val
  for initiative in vm.initiatives:
    if initiative.id == id: return initiative

proc select*(vm: InitiativesVM; id: string) =
  vm.selectedId.val = id

proc toggleFolded*(vm: InitiativesVM; id: string) =
  ## Folds or unfolds an initiative's node of the tree.
  let at = vm.folded.find(id)
  if at >= 0: vm.folded.delete(at) else: vm.folded.add id
  vm.revision.val = vm.revision.val + 1

proc toggleExpanded*(vm: InitiativesVM; id: string) =
  ## Shows all of an initiative's sessions, or only the first few again.
  let at = vm.expanded.find(id)
  if at >= 0: vm.expanded.delete(at) else: vm.expanded.add id
  vm.revision.val = vm.revision.val + 1

proc summaryText*(vm: InitiativesVM): string =
  ## `5 initiatives · 22 sessions · 3 need input`.
  let rows = vm.rows
  var sessions, needs = 0
  for row in rows:
    sessions += row.sessions.len + row.missingSessions
    needs += row.sessionCounts[saNeedsInput]
  var parts = @[$rows.len & (if rows.len == 1: " initiative" else: " initiatives"),
                $sessions & (if sessions == 1: " session" else: " sessions")]
  if needs > 0: parts.add $needs & (if needs == 1: " needs input" else: " need input")
  var unattached = 0
  for session in vm.directory.sessions:
    if session.planId.len == 0: inc unattached
  if unattached > 0:
    parts.add $unattached & " in no initiative"
  parts.join(" \xC2\xB7 ")

proc startOver(vm: InitiativesVM) =
  vm.initiatives = @[]
  vm.directory = initSessionDirectory()
  vm.nowMs = 0
  vm.selectedId.val = ""
  vm.sessionsChanged()

proc restart*(vm: InitiativesVM) =
  ## Starts over, as after a source's reset: the initiatives, their sessions
  ## and the selection are dropped with the data they came from; folded and
  ## expanded nodes are the reader's and stay. Then the panel loads again.
  ## (A source's reset reaches the panel through its listing, which starts
  ## every reader over and then asks once.)
  vm.startOver()
  vm.load()
