## `FleetSnapshotVM`: the sessions family's LIST variant -- the reactive view
## of an Agent Harbor fleet's sessions, the data behind a fleet overview panel
## (a scannable table of every session, waiting-for-a-person first; the
## counterpart of the AH WebUI's session feed, inventory items INV-P2-01 and
## INV-P2-12). The tab-strip variant over the same domain is
## `session_tabs_vm.nim`.
##
## It reads through an `AgentHarborDataSource` and publishes:
##
## - the load state (`state`, `error`): loading until the source answers,
##   then ready or error;
## - the fleet's sessions as presentation rows (`rows`), filtered by
##   category (`filter`) and ordered with the sessions that wait for a person
##   first, then by most recent activity;
## - the count of sessions per category (`counts`), for the filter strip;
## - the selected session (`selectedId`), whose event history it loads on
##   selection (`selectedEvents`, `eventsState`).
##
## Text formatting (agent labels, ages, activity lines) is done here rather
## than in a view so every front-end, and every headless test, reads the same
## words. The rules beneath it -- effective status, the title's fallback, the
## activity digest -- are nim-agents' (`nim_agents/agent_harbor/*`).
##
## A row's activity is a digest (`digestActivity`): every distinct recent
## line once, counted, the most informative first, less the line a failed
## row's failure text already shows. A row shows the first line;
## `expandedId` names the one row that shows them all.
##
## The fleet is held as nim-agents' fleet fold (`fleet_fold.FleetFold`): a
## loaded snapshot is a fold of one listing, and `apply` folds the frames that
## follow it (a session starting, changing state, ending or being removed, its
## listing entry, its events), so the list follows a live feed or a played-back
## run after its first snapshot. A list that is only ever loaded shows exactly
## the snapshot, as before.
##
## Those frames reach it through the seam: `load` subscribes to the source's
## fleet frames (`subscribeFleetFrames`) and resets (`subscribeResets`)
## before it asks for the listing, so a live or playback source moves the
## list with no host call; a reset (a playback source seeking backwards)
## restarts it (`restart`). Disposing the viewmodel unsubscribes it. `feeds`
## reports each subscription (an error when the source does not provide the
## kind; a source that only answers loads leaves the list as loaded).
##
## Both loads are async values (`source_loads.nim`): the listing's, and the
## selected session's event history, whose question is `selectedId` (none
## for ""). `state`, `error`, `selectedEvents`, `eventsState` and
## `eventsError` are derived from them; a reload's answer replaces an older
## one still out, an answer for a session no longer selected is dropped,
## and an answer that comes after the viewmodel was disposed moves nothing.
## `readiness` records when the listing is shown (element `fleet`), per
## load; `eventsReadiness` when the selected session's history is
## (`session-events`), per selection, from what is shown once a batch that
## moved the selection has ended (`markShownAnswers`).
##
## **The listing is a `FleetListing`** (`fleet_listing.nim`). Made over a
## source, the list makes its own, in its own root, and ends it with itself;
## made over a listing (`newFleetSnapshotVM(listing)`), it reads the one a
## host made for every surface it composes over that source (the tab strips,
## the control center), and leaves it to the host. The listing asks the
## source, follows its frames and resets and hands each to the list, which
## folds them into its own fold; `feeds.frames` and `feeds.resets` are the
## listing's. `state` and `error` are the listing's load, `asIdle` until the
## list's own first `load`.

import std/[algorithm, strutils]
import isonim/core/[signals, computation, owner, batch]
import isonim/viewmodel
import nim_agents/agent_harbor/[session_directory, activity_digest, fleet_fold]
import ./data_source
import ./source_feed
import ./source_loads
import ./progress_pie
import ./fleet_listing

export data_source, source_feed, viewmodel, signals, computation,
  activity_digest, fleet_fold, progress_pie, fleet_listing

const
  FleetActivityLineLimit* = 3
    ## The most activity lines an expanded row shows (the AH WebUI shows
    ## three, inventory INV-P2-25); a collapsed row shows one.
  FleetWithheldPromptText* = "prompt withheld"
    ## Said beside a title that is not the prompt, when the server withheld it.
  FleetEmptyPromptText* = "no prompt"

type
  FleetFilter* = enum
    ffAll = "all"
    ffNeedsInput = "needs-input"
    ffRunning = "running"
    ffQueued = "queued"
    ffFailed = "failed"
    ffEnded = "ended"

  FleetRow* = object
    ## One session as a list row shows it.
    id*: string
    shortId*: string
    title*: string
    titleIsPlaceholder*: bool  ## a placeholder, rendered muted
    titleSource*: string       ## `prompt`, `name`, `branch`, `workspace` or `id`
    promptNote*: string        ## "prompt withheld" / "no prompt" when the title is not the prompt
    labelTooltip*: string      ## where a non-prompt title came from
    initiative*: string
    workspace*: string         ## the workspace, unless it is already the title
    category*: FleetCategory
    pie*: ProgressPie
      ## Its category and its session's plan progress in one indicator
      ## (`progress_pie`).
    status*: FleetStatus
    statusLabel*: string
    agentLabel*: string
    agentCount*: int
    host*: string
    repository*: string
    branch*: string
    ageLabel*: string          ## since the last update
    durationLabel*: string     ## start to end, or to the snapshot, when live
    needsInput*: bool
    inputSource*: string
    failureText*: string
    activity*: seq[string]
      ## The digest's lines as shown, most informative first, at most
      ## `FleetActivityLineLimit`.
    activityLevels*: seq[string]
    activityMore*: int
      ## Distinct lines beyond those in `activity`.
    selected*: bool
    expanded*: bool

  FleetCounts* = object
    total*: int                ## sessions the server reports in all
    listed*: int               ## sessions this snapshot holds
    byCategory*: array[FleetCategory, int]
    withheldPrompts*: int      ## sessions whose prompt the server withheld

  FleetSnapshotVM* = ref object of ViewModel
    source: AgentHarborDataSource
    fold: FleetFold
    revision*: Signal[int]
      ## Moves whenever the fleet changes (a load answers, or a folded frame
      ## changes it); tracked reads depend on it.
    state*: Memo[AsyncState]
      ## The listing's load: `asIdle` before `load`, `asLoading` while it is
      ## out (a reload too), `asReady`, `asError` with `error`.
    error*: Memo[string]
    filter*: Signal[FleetFilter]
    selectedId*: Signal[string]
    expandedId*: Signal[string]
      ## The row that shows all its activity lines ("" for none).
    selectedEvents*: Memo[SessionEventHistory]
      ## The selected session's history once it is loaded; until then (and
      ## when its load failed) an empty history of the selected session.
    eventsState*: Memo[AsyncState]
      ## The selected session's load: `asIdle` with no selection.
    eventsError*: Memo[string]
    loaded: Signal[bool]
      ## True from the first `load`: the list reads its listing.
    shared: FleetListing
      ## The listing the fleet comes from: the list's own, or a host's.
    reader: ListingReader
      ## The list as one of the listing's readers.
    events: AsyncValue[SessionEventHistory]
      ## The selected session's history; its question is `selectedId`.
    readiness*: ReadinessMarks
      ## Per load of the listing: `fleet` is shown.
    eventsReadiness*: ReadinessMarks
      ## Per selection (and per retry of a failed one): `session-events`.
    feeds: SourceFeeds
      ## The listing's frames and resets (`readerFeeds`).

proc apply*(vm: FleetSnapshotVM; frame: FleetFrame): FoldOutcome
proc startOver(vm: FleetSnapshotVM)

proc listingReaderOf(vm: FleetSnapshotVM): ListingReader =
  ## The list as a reader of its listing. A procedure of its own, so the
  ## hooks' closures hold the list and nothing else of its constructor.
  let target = vm
  newListingReader(
    answered = proc(snapshot: FleetSnapshot) =
      target.fold = initFleetFold(snapshot)
      target.revision.val = target.revision.val + 1,
    failed = nil,   # the failure is the listing's `state` and `error`
    frame = proc(frame: FleetFrame): bool = target.apply(frame) == foApplied,
    resumed = nil,  # the list does not apply resumes
    reset = proc() =
      target.startOver()
      target.readiness.beginLoad(),
    marks = vm.readiness, element = "fleet")

proc buildFleetSnapshotVM(source: AgentHarborDataSource;
                          given: FleetListing): FleetSnapshotVM =
  withViewModel proc(dispose: proc()): FleetSnapshotVM =
    # Over a source, the list's own listing, made in its root so it ends
    # with the list; over a listing, the host's, which it never ends.
    let shared = if given.isNil: newFleetListing(source) else: given
    let own = newSourceFeeds()
    let vm = FleetSnapshotVM(
      source: shared.source, feeds: shared.readerFeeds(own), shared: shared,
      fold: initFleetFold(),
      revision: createSignal(0),
      filter: createSignal(ffAll),
      selectedId: createSignal(""),
      expandedId: createSignal(""),
      loaded: createSignal(false),
      readiness: newReadinessMarks("agent-harbor:"),
      eventsReadiness: newReadinessMarks("agent-harbor:"))
    vm.reader = vm.listingReaderOf()
    let reader = vm.reader
    # Disposing the viewmodel's root unsubscribes it from its source and
    # takes it off its listing's readers; the listing goes on for the others.
    onCleanup proc() =
      own.close()
      shared.leave(reader)
    let target = vm
    proc selection(): Option[string] =
      let id = target.selectedId.val
      if id.len > 0: some(id) else: none(string)
    vm.events = createSourceLoad[string, SessionEventHistory](
      selection,
      proc(id: string; done: EventsCallback) =
        target.source.loadSessionEvents(id, done),
      proc(id: string; history: SessionEventHistory) = discard)
    # Each `select` begins the marks, and a selection moved away and back
    # inside one batch keeps its flight and is not answered again: its marks
    # are recorded from what is shown, not as an answer is delivered
    # (`markShownAnswers`).
    markShownAnswers(vm.events, selection, vm.eventsReadiness, "session-events")
    let events = vm.events
    vm.state = createMemo(proc(): AsyncState =
      if target.loaded.val: shared.state else: asIdle)
    vm.error = createMemo(proc(): string =
      if target.loaded.val: shared.error else: "")
    vm.selectedEvents = createMemo(proc(): SessionEventHistory =
      if events.ready: events.val
      else: SessionEventHistory(sessionId: target.selectedId.val))
    vm.eventsState = createMemo(proc(): AsyncState = asyncStateOf(events.status))
    vm.eventsError = createMemo(proc(): string = events.error)
    vm

proc newFleetSnapshotVM*(source: AgentHarborDataSource): FleetSnapshotVM =
  ## A viewmodel over `source`, with a listing of its own that ends with it.
  ## Nothing is loaded until `load` is called, so a story or a test can
  ## observe the idle state too.
  buildFleetSnapshotVM(source, nil)

proc newFleetSnapshotVM*(listing: FleetListing): FleetSnapshotVM =
  ## A viewmodel over a host's `listing` (and its source), shared with the
  ## other surfaces the host composes over it; the host ends the listing.
  ## Nothing is loaded until `load`.
  buildFleetSnapshotVM(listing.source, listing)

proc listing*(vm: FleetSnapshotVM): FleetListing =
  ## The listing the fleet comes from.
  vm.shared

proc sourceLabel*(vm: FleetSnapshotVM): string =
  if vm.source.isNil: "" else: vm.source.label

proc snapshot*(vm: FleetSnapshotVM): FleetSnapshot =
  ## Tracked read of the whole fleet, as a listing taken at the moment of the
  ## last frame folded (the loaded snapshot itself until a frame arrives).
  discard vm.revision.val
  vm.fold.snapshot

proc feeds*(vm: FleetSnapshotVM): SourceFeeds =
  ## The list's subscriptions to its source (`frames`, `resets`).
  vm.feeds

proc load*(vm: FleetSnapshotVM) =
  ## Reads the session list from the listing: its first load joins the
  ## listing's latest answer or load, a later one asks the source again (see
  ## `fleet_listing.nim`). The state is `asLoading` until the source
  ## answers; a load while one is out replaces it. The listing subscribes to
  ## the source's fleet frames and resets before it asks, so no frame falls
  ## between the answer and the subscription. Starts the listing's readiness
  ## marks again.
  vm.readiness.beginLoad()
  if not untrack(proc(): bool = vm.loaded.val): vm.loaded.val = true
  vm.shared.join(vm.reader)

proc matches(filter: FleetFilter; category: FleetCategory): bool =
  case filter
  of ffAll: true
  of ffNeedsInput: category == fcNeedsInput
  of ffRunning: category == fcRunning
  of ffQueued: category == fcQueued
  of ffFailed: category == fcFailed
  of ffEnded: category == fcEnded

proc repositoryLabel(url: string): string =
  ## `owner/name` of a repository URL; the URL itself when it has no path.
  var s = url
  if s.endsWith(".git"): s = s[0 ..< ^4]
  let parts = s.split({'/', ':'})
  if parts.len >= 2 and parts[^1].len > 0 and parts[^2].len > 0:
    parts[^2] & "/" & parts[^1]
  else:
    s

proc failureOf*(session: FleetSession): string =
  ## Why a failed session failed (inventory INV-P2-16): its last error-level
  ## log line, else its last log line of any level (the server logs a
  ## process's exit, `[exit] status=143`, at info level), else the reason
  ## the data source found in the session's history, else nothing --
  ## a failure the server gave no reason for shows no invented one.
  ## The listing and the history are judged by the same rule
  ## (`failureReasonOf`), so a line a capture scrubbed is never a reason in
  ## either.
  if session.category != fcFailed: return ""
  result = failureReasonOf(session.recent.reversed)
  if result.len == 0: result = session.failureReason

proc toRow(session: FleetSession; digest: openArray[DigestLine]; nowMs: int64;
           selected: string; expanded = ""): FleetRow =
  # nim-agents' rule (`session_directory.titleOf`): the prompt, else the
  # session's name, branch or workspace, else its short id.
  let (title, labelSource) = session_directory.titleOf(session)
  let source = $labelSource
  result = FleetRow(
    id: session.id,
    shortId: if session.id.len > 8: session.id[0 ..< 8] else: session.id,
    title: title,
    titleIsPlaceholder: source == "id",
    titleSource: source,
    promptNote: if source == "prompt": ""
                elif session.promptWithheld: FleetWithheldPromptText
                else: FleetEmptyPromptText,
    labelTooltip: if source in ["prompt", "id"]: ""
                  else: source & (if session.labelSource.len > 0: ", from " & session.labelSource else: ""),
    initiative: session.initiative,
    workspace: if session.workspaceName == title: "" else: session.workspaceName,
    category: session.category,
    pie: pieOf(session.category, session.planDone, session.planTotal),
    status: session.status,
    statusLabel: session.effectiveStatusLabel,
    agentLabel: agentLabel(session.agentSoftware, session.agentVersion),
    agentCount: session.agentCount,
    host: session.host,
    repository: if session.repoUrl.len > 0: repositoryLabel(session.repoUrl)
                else: "",
    branch: if session.branch == title: "" else: session.branch,
    ageLabel: ageLabel(nowMs, session.lastActivityMs),
    durationLabel: durationLabel(
      if session.startedAtMs > 0: session.startedAtMs else: session.createdAtMs,
      if session.endedAtMs > 0: session.endedAtMs
      elif session.status.isActive: nowMs
      else: 0),
    needsInput: session.category == fcNeedsInput,
    inputSource: session.awaitingInputSource,
    failureText: session.failureOf,
    selected: session.id == selected,
    expanded: session.id == expanded)
  # A failed row already shows why it failed (`failureText`, in red); the
  # digest line that reason was read from (`failureReasonOf`: the newest
  # error-level log line) would say it a second time, right under it. The
  # row shows it once, as the failure; the activity lines hold the rest.
  var lines: seq[DigestLine]
  for line in digest:
    if result.failureText.len > 0 and line.text == result.failureText: continue
    lines.add line
  let shown = min(lines.len, FleetActivityLineLimit)
  for i in 0 ..< shown:
    result.activity.add lines[i].lineText
    result.activityLevels.add lines[i].level
  result.activityMore = lines.len - shown

proc rowsOf*(fold: FleetFold; filter: FleetFilter;
             selected = ""; expanded = ""): seq[FleetRow] =
  ## The ordering every front-end shows, untracked: sessions waiting for a
  ## person first, then running, queued, failed and ended; within a category
  ## the most recently active first, the session id breaking ties so the
  ## order is total. Each row's activity is the digest the fold last
  ## recomputed for its session; ages are measured from the fold's clock.
  var sessions: seq[FleetSession]
  for session in fold.sessions:
    if filter.matches(session.category):
      sessions.add(session)
  sessions.sort proc(a, b: FleetSession): int =
    result = cmp(ord(a.category), ord(b.category))
    if result == 0: result = cmp(b.lastActivityMs, a.lastActivityMs)
    if result == 0: result = cmp(a.id, b.id)
  for session in sessions:
    result.add(session.toRow(fold.digestOf(session.id), fold.capturedAtMs,
                             selected, expanded))

proc rowsOf*(snapshot: FleetSnapshot; filter: FleetFilter;
             selected = ""; expanded = ""): seq[FleetRow] =
  ## The rows of one listing (`rowsOf` over a fold of it).
  rowsOf(initFleetFold(snapshot), filter, selected, expanded)

proc rows*(vm: FleetSnapshotVM): seq[FleetRow] =
  ## Tracked: depends on the fleet, the filter and the selection.
  discard vm.revision.val
  rowsOf(vm.fold, vm.filter.val, vm.selectedId.val, vm.expandedId.val)

proc countsOf*(fold: FleetFold): FleetCounts =
  ## What the filter strip counts, untracked.
  result = FleetCounts(total: fold.total, listed: fold.len,
                       byCategory: fold.counts)
  for session in fold.sessions:
    if session.promptWithheld: inc result.withheldPrompts

proc counts*(vm: FleetSnapshotVM): FleetCounts =
  ## Tracked: depends on the fleet only, so a filter change does not move
  ## the counts.
  discard vm.revision.val
  vm.fold.countsOf

proc anyInitiative*(vm: FleetSnapshotVM): bool =
  ## Tracked: whether any session of the fleet names an initiative -- over
  ## the whole fleet, not the filtered rows, so a filter that leaves few
  ## rows (or none) does not change which columns a wide list draws.
  discard vm.revision.val
  for session in vm.fold.sessions:
    if session.initiative.len > 0: return true
  false

proc capturedAgeLabel*(vm: FleetSnapshotVM): string =
  ## When the snapshot was taken (for a fleet that follows frames, the
  ## moment of the last one), as `YYYY-MM-DD HH:MM UTC`; empty if unknown.
  discard vm.revision.val
  let ms = vm.fold.capturedAtMs
  if ms <= 0: return ""
  # Civil date from days since the epoch (Hinnant's civil_from_days).
  let z = ms div 86_400_000 + 719468
  let era = (if z >= 0: z else: z - 146096) div 146097
  let doe = z - era * 146097
  let yoe = (doe - doe div 1460 + doe div 36524 - doe div 146096) div 365
  let doy = doe - (365 * yoe + yoe div 4 - yoe div 100)
  let mp = (5 * doy + 2) div 153
  let day = doy - (153 * mp + 2) div 5 + 1
  let month = if mp < 10: mp + 3 else: mp - 9
  let year = yoe + era * 400 + (if month <= 2: 1 else: 0)
  let secs = (ms mod 86_400_000) div 1000
  proc two(v: int64): string = (if v < 10: "0" else: "") & $v
  $year & "-" & two(month) & "-" & two(day) & " " & two(secs div 3600) & ":" &
    two((secs mod 3600) div 60) & " UTC"

proc apply*(vm: FleetSnapshotVM; frame: FleetFrame): FoldOutcome =
  ## Folds one frame that follows the loaded snapshot (`fleet_fold.apply`)
  ## and tells what it did; the list moves only when the fleet changed. A
  ## frame that arrives before the first load answers is folded into an
  ## empty fleet, which that answer then replaces. A selected or expanded
  ## session the frame removed is no longer selected or expanded.
  result = vm.fold.apply(frame)
  if result != foApplied: return
  if vm.selectedId.val.len > 0 and vm.fold.find(vm.selectedId.val) < 0:
    vm.selectedId.val = ""   # its events go with it (`events` is idle)
  if vm.expandedId.val.len > 0 and vm.fold.find(vm.expandedId.val) < 0:
    vm.expandedId.val = ""
  vm.revision.val = vm.revision.val + 1

proc applyFrame*(vm: FleetSnapshotVM; frame: LifecycleFrame): FoldOutcome =
  ## A lifecycle frame from the feed, as the tab strip takes it.
  vm.apply(lifecycleFrame(frame))

proc startOver(vm: FleetSnapshotVM) =
  vm.selectedId.val = ""   # its events go with it (`events` is idle)
  vm.expandedId.val = ""

proc restart*(vm: FleetSnapshotVM) =
  ## Starts over, as after a source's reset: the selection, its events and
  ## the expanded row are dropped (they named sessions of a fleet that is
  ## void), the filter is kept (the reader's choice, not the data's), and
  ## the list loads again. (A source's reset reaches the list through its
  ## listing, which starts every reader over and then asks once.)
  vm.startOver()
  vm.load()

proc setFilter*(vm: FleetSnapshotVM; filter: FleetFilter) =
  vm.filter.val = filter

proc toggleExpanded*(vm: FleetSnapshotVM; sessionId: string) =
  ## Shows all of a row's activity lines, or folds them back to one.
  vm.expandedId.val = if vm.expandedId.val == sessionId: "" else: sessionId

proc select*(vm: FleetSnapshotVM; sessionId: string) =
  ## Selects a session and loads its event history (`selectedId` is the
  ## events' question; "" selects none); selecting the selected session
  ## again keeps it (a row click is not a toggle), unless its load failed,
  ## which it then asks again.
  if untrack(proc(): string = vm.selectedId.val) == sessionId:
    if vm.events.status == AsyncStatus.failed:
      vm.eventsReadiness.beginLoad()
      vm.events.refresh(pending = true)
    return
  if sessionId.len > 0: vm.eventsReadiness.beginLoad()
  vm.selectedId.val = sessionId
