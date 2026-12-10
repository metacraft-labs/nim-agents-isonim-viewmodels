## `InitiativeTabStripVM`: the sessions family's INITIATIVE TAB BAR variant
## -- the tab bar of a front-end that groups agent work by initiative
## (CodeTracer's "CodeTracer as an Agent Harbor front-end": one tab per
## active initiative, alongside ordinary session tabs).
##
## What it publishes:
##
## - the tabs (`tabs`): first one tab per initiative -- its name, its state at
##   a glance (`InitiativeState`: needs input, working, blocked, idle, ended)
##   and `n/m` milestones -- then a tab per open session launched for no
##   initiative; a session of an initiative is selected inside its
##   initiative's tab (`selectedSessionOf`);
## - the recordings loaded for the active initiative, as the recording
##   switcher's numbered buttons (`recordingButtonsOf`; the host says which
##   recordings it has loaded, `setRecordings`);
## - the progress popup of the initiative under the pointer (`popupOf`);
## - `N Agent Harbor sessions` (`elsewhereCount` and `elsewhereLabel`, which a
##   view draws as a count badge and its label): the sessions started on another front-end
##   that no tab shows yet (`elsewhere`), each with its initiative and state,
##   brought into view by `openSession` -- as a tab of its own, or selected
##   inside its initiative's tab;
## - Previous / Next over the sessions waiting for the operator
##   (`stepInbox`), and auto-switch: when the active session stops waiting
##   because its instruction arrived, Next is taken on its own.
##
## Like the session tab strip (`session_tabs_vm.nim`), it reads through the
## data-source seam (`loadFleet`, `loadInitiatives`) and follows the source
## after the load through the seam's subscriptions, which `load` opens first
## and disposing the viewmodel cancels: fleet frames (`applyFleetFrame`),
## resumes (`markResumed`, so auto-switch moves on), recording states
## (`applyRecording`: a recording appears loading, then turns ready or
## fails), initiative progress events (`applyProgress`) and resets
## (`restart`). So a live or playback source drives it event by event; a
## source that only answers loads leaves it as loaded, and `feeds` reports
## each subscription. Which tab is active depends on the tabs and the
## reader's choice, not on how the tabs came: a bar that followed the
## source and one loaded at the same moment show the same active tab
## (`keepAnActiveTab`). Front-end neutral: every width it counts is a field
## in the renderer's unit, set to the web's pixels by default; a terminal
## front-end sets cells.
##
## Both loads are async values (`source_loads.nim`). `state` and `error` are
## derived from the two together: `asLoading` until both have settled, then
## `asError` if either failed (the listing's reason first), else `asReady`.
## Each answer is folded into the bar's own copy as it comes, so a tracked
## reader sees it at once; a failure keeps what an earlier answer showed. A
## reload's answers replace older ones still out, and an answer that comes
## after the bar was disposed moves nothing. `readiness` records when each
## load's answer is shown (elements `initiative-tabs` and
## `initiative-tab-sessions`), per `load`.
##
## **The listing is a `FleetListing`** (`fleet_listing.nim`). Made over a
## source, the bar makes its own, in its own root, and ends it with itself;
## made over a listing (`newInitiativeTabStripVM(listing, …)`), it reads the
## one a host made for every surface it composes over that source (the
## session tab strip, the fleet list, the control center), and leaves it to
## the host. The listing asks the source, follows its frames, resumes and
## resets and hands each to the bar, which folds them into its own copy;
## `feeds.frames`, `feeds.resumes` and `feeds.resets` are the listing's. The
## listing's part of `state` reads `asIdle` until the bar's own first
## `load`.

import std/[strutils, tables]
import isonim/core/[signals, computation, owner, batch]
import isonim/viewmodel
import ./data_source
import ./source_loads
import ./session_items
import ./recording_switcher
import ./source_feed
import ./tab_layout
import ./fleet_listing

export data_source, session_items, recording_switcher, source_feed, tab_layout,
  viewmodel, signals, computation, fleet_listing

type
  StripTabKind* = enum
    stkInitiative = "initiative"
    stkSession = "session"

  StripTab* = object
    kind*: StripTabKind
    id*: string                 ## the initiative's or the session's id
    title*: string
    progressText*: string       ## `3/19` (initiatives)
    state*: InitiativeState     ## initiatives
    pie*: ProgressPie
      ## The tab's indicator (`progress_pie`): an initiative's state and its
      ## milestones, or a session tab's own (`session.pie`).
    session*: SessionItem       ## session tabs: the session
    tooltip*: string
    active*: bool

  ElsewhereSession* = object
    item*: SessionItem
    initiativeTitle*: string

  InitiativePopup* = object
    ## The hover popup: what Agent Harbor's initiative progress popup shows.
    id*: string
    title*: string
    state*: InitiativeState
    headline*: string           ## `3 of 19 milestones · 16%`
    statusCounts*: array[MilestoneStatusClass, int]
    currentMilestone*: string
    executiveSummary*: string
    sessions*: seq[SessionItem]

  InitiativeTabStripVM* = ref object of ViewModel
    source: AgentHarborDataSource
    directory: SessionDirectory
    initiatives: seq[Initiative]
    nowMs: int64
    openIds: seq[string]
    selectedSession: Table[string, string]   ## initiative -> session
    recordings: Table[string, seq[RecordingEntry]]
    activeRecording: Table[string, string]
    sourceRecordings: seq[string]
      ## Initiatives whose recordings came from the source (dropped when it
      ## starts over); the host's own (`setRecordings`) are kept.
    feeds: SourceFeeds
      ## The listing's frames, resumes and resets, and the bar's own
      ## recordings and progress feeds (`readerFeeds`).
    policy*: SessionPolicy
    revision*: Signal[int]
    state*: Memo[AsyncState]
      ## Both loads together: `asIdle` before `load`, `asLoading` until both
      ## have settled (a reload too), then `asError` with `error` if either
      ## failed, else `asReady`.
    error*: Memo[string]
      ## The failed load's reason while `state` reads `asError` (the
      ## listing's when both failed), "" otherwise.
    loaded: Signal[bool]
      ## True from the first `load`: the initiatives' question is asked and
      ## the bar reads its listing.
    plans: AsyncValue[seq[Initiative]]
    shared: FleetListing
      ## The listing the sessions come from: the bar's own, or a host's.
    reader: ListingReader
      ## The bar as one of the listing's readers.
    readiness*: ReadinessMarks
      ## Per `load`: `initiative-tabs` (the initiatives' tabs) and
      ## `initiative-tab-sessions` (the listing's sessions: their tabs, the
      ## sessions started elsewhere, the inbox) are shown.
    activeTab*: Signal[string]
      ## `initiative:<id>` or `session:<id>`; "" for none. Once both loads
      ## have answered, the first tab is active whenever no tab is, whether
      ## the tabs came with a load's answer or with a frame
      ## (`keepAnActiveTab`).
    popupId*: Signal[string]
      ## The initiative whose progress popup shows ("" for none).
    elsewhereOpen*: Signal[bool]
    autoSwitch*: Signal[bool]
    overflowOpen*: Signal[bool]
    stripWidth*: Signal[int]
      ## The width the tab bar has, in the renderer's unit (0: unknown, every
      ## tab is drawn).
    tabMinWidth*: int
      ## A tab's narrowest in that unit (`InitiativeTabMinWidthPx` on the
      ## web).
    tabGap*: int
      ## The space between two tabs, in that unit (`TabGapPx` on the web).
    controlsWidth*: int
      ## Previous/Next, `N Agent Harbor sessions`, the overflow chip and
      ## "+" together, in that unit (`InitiativeBarControlsPx` on the web).
    compactControlsWidth*: int
      ## The same on a compact bar (`InitiativeBarCompactControlsPx`).
    stackedControlsWidth*: int
      ## What stays on the tabs' line of a stacked bar: the overflow chip and
      ## "+" (`InitiativeBarChipPx`).
    activeTabExtra*: int
      ## How much wider than `tabMinWidth` the active tab is drawn
      ## (`ActiveInitiativeExtraPx`).
    compactActiveTabExtra*: int
      ## The same on a compact bar (`ActiveInitiativeExtraCompactPx`).
    compactBelow*: int
      ## Narrower than this, the bar is compact (`InitiativeBarCompactBelowPx`).
    stackedBelow*: int
      ## Narrower than this, the bar is stacked (`InitiativeBarStackedBelowPx`).

const
  InitiativeTabMinWidthPx* = 192
    ## An initiative tab's narrowest on the web: 12rem (a mark, a name and
    ## `n/m`; the active one also holds its recording buttons).
  InitiativeBarControlsPx* = 425 + 32 + 46
    ## Everything on the tabs' line that is not a tab, on the web: the
    ## right-hand group (the sessions started elsewhere as a count badge and
    ## its label, Previous/Next with the position, `Auto-switch: off`; 425px
    ## measured at 1440px), "+" after the last tab (32) and the overflow chip
    ## (46), with their gaps.
  InitiativeBarCompactControlsPx* = 161 + 32 + 46
    ## The same, compact: the badge alone, the two steps and `Auto: off`
    ## (161px measured at 760px), "+" and the chip.
  InitiativeBarCompactBelowPx* = 960
    ## Narrower than this, the bar is compact.
  InitiativeBarStackedBelowPx* = 480
    ## Narrower than this, the controls take a second line under the tabs:
    ## beside even one tab they would push "+" out of the bar.
  InitiativeBarChipPx* = 46 + 32
    ## The overflow chip and "+" with their gaps, which stay on the tabs'
    ## line of a stacked bar.
  ActiveInitiativeExtraPx* = 110
    ## The room the active tab takes beyond the narrowest: its recording
    ## buttons (on a compact bar one and `+N`: ActiveInitiativeExtraCompactPx).
  ActiveInitiativeExtraCompactPx* = 50
  RecordingSlots* = 5
    ## Recording buttons the active tab draws before `+N`: with its mark,
    ## name and `n/m`, five keep the tab inside its widest (20rem on the web).
  RecordingSlotsCompact* = 1
    ## A compact bar draws only the active recording and `+N`.
  OwnFrontEnd* = "codetracer"
    ## Sessions this front-end started open as tabs on their own; the others
    ## wait behind `N Agent Harbor sessions`.

proc initiativeKey*(id: string): string = "initiative:" & id
proc sessionKey*(id: string): string = "session:" & id

proc openOwn(vm: InitiativeTabStripVM)
proc settle(vm: InitiativeTabStripVM)
proc applyFleetFrame*(vm: InitiativeTabStripVM; frame: FleetFrame): bool
proc markResumed*(vm: InitiativeTabStripVM; sessionId: string; atMs = 0'i64)
proc startOver(vm: InitiativeTabStripVM)
proc loadOwn(vm: InitiativeTabStripVM)

proc listingReaderOf(vm: InitiativeTabStripVM): ListingReader =
  ## The bar as a reader of its listing. A procedure of its own, so the
  ## hooks' closures hold the bar and nothing else of its constructor.
  let target = vm
  newListingReader(
    answered = proc(snapshot: FleetSnapshot) =
      target.nowMs = snapshot.capturedAtMs
      target.directory.replaceAll(snapshot.sessions)
      target.openOwn()
      target.settle(),
    # A failure leaves the copy an earlier answer made; the bar settles.
    failed = proc(error: string) = target.settle(),
    frame = proc(frame: FleetFrame): bool = target.applyFleetFrame(frame),
    resumed = proc(event: ResumeEvent): bool =
      let before = target.revision.val
      target.markResumed(event.sessionId, event.atMs)
      target.revision.val != before,
    reset = proc() =
      target.startOver()
      target.loadOwn(),
    marks = vm.readiness, element = "initiative-tab-sessions")

proc buildInitiativeTabStripVM(source: AgentHarborDataSource; given: FleetListing;
                               policy: SessionPolicy): InitiativeTabStripVM =
  withViewModel proc(dispose: proc()): InitiativeTabStripVM =
    # Over a source, the bar's own listing, made in its root so it ends
    # with the bar; over a listing, the host's, which it never ends.
    let shared = if given.isNil: newFleetListing(source) else: given
    let own = newSourceFeeds()
    let vm = InitiativeTabStripVM(
      source: shared.source, directory: initSessionDirectory(), policy: policy,
      feeds: shared.readerFeeds(own), shared: shared,
      selectedSession: initTable[string, string](),
      recordings: initTable[string, seq[RecordingEntry]](),
      activeRecording: initTable[string, string](),
      revision: createSignal(0), loaded: createSignal(false),
      readiness: newReadinessMarks("agent-harbor:"),
      activeTab: createSignal(""),
      popupId: createSignal(""), elsewhereOpen: createSignal(false),
      autoSwitch: createSignal(false), overflowOpen: createSignal(false),
      stripWidth: createSignal(0), tabMinWidth: InitiativeTabMinWidthPx,
      tabGap: TabGapPx, controlsWidth: InitiativeBarControlsPx,
      compactControlsWidth: InitiativeBarCompactControlsPx,
      stackedControlsWidth: InitiativeBarChipPx,
      activeTabExtra: ActiveInitiativeExtraPx,
      compactActiveTabExtra: ActiveInitiativeExtraCompactPx,
      compactBelow: InitiativeBarCompactBelowPx,
      stackedBelow: InitiativeBarStackedBelowPx)
    vm.reader = vm.listingReaderOf()
    let reader = vm.reader
    # Disposing the viewmodel's root unsubscribes it from its source and
    # takes it off its listing's readers; the listing goes on for the others.
    onCleanup proc() =
      own.close()
      shared.leave(reader)
    let target = vm
    proc asked(): Option[AgentHarborDataSource] =
      if target.loaded.val: some(target.source) else: none(AgentHarborDataSource)
    # The initiatives first, as the bar always asked. Each answer becomes
    # the bar's own copy, which the source's events then move; a failure
    # leaves the copy an earlier answer made (nothing is withdrawn), and
    # either way the bar settles (`settle`).
    vm.plans = createSourceLoad[AgentHarborDataSource, seq[Initiative]](
      asked,
      proc(source: AgentHarborDataSource; done: InitiativesCallback) =
        source.loadInitiatives(done),
      proc(source: AgentHarborDataSource; initiatives: seq[Initiative]) =
        target.initiatives = initiatives
        target.settle(),
      vm.readiness, "initiative-tabs",
      onFailed = proc(source: AgentHarborDataSource; error: string) =
        target.settle())
    let plans = vm.plans
    # The join of the two loads, as the bar always reported it: it waits
    # for both, then fails if either did.
    vm.state = createMemo(proc(): AsyncState =
      let p = asyncStateOf(plans.status)
      let l = if target.loaded.val: shared.state else: asIdle
      if p == asIdle and l == asIdle: asIdle
      elif p == asLoading or l == asLoading: asLoading
      elif p == asError or l == asError: asError
      else: asReady)
    let state = vm.state
    vm.error = createMemo(proc(): string =
      if state.val != asError: ""
      elif target.loaded.val and shared.state == asError: shared.error
      else: plans.error)
    vm

proc newInitiativeTabStripVM*(source: AgentHarborDataSource;
                              policy = tabStripSessionPolicy()): InitiativeTabStripVM =
  ## The bar over `source`, with a listing of its own that ends with it.
  ## Nothing is loaded until `load`.
  buildInitiativeTabStripVM(source, nil, policy)

proc newInitiativeTabStripVM*(listing: FleetListing;
                              policy = tabStripSessionPolicy()): InitiativeTabStripVM =
  ## The bar over a host's `listing` (and its source), shared with the other
  ## surfaces the host composes over it; the host ends the listing. Nothing
  ## is loaded until `load`.
  buildInitiativeTabStripVM(listing.source, listing, policy)

proc listing*(vm: InitiativeTabStripVM): FleetListing =
  ## The listing the sessions come from.
  vm.shared

proc sourceLabel*(vm: InitiativeTabStripVM): string =
  if vm.source.isNil: "" else: vm.source.label

proc bump(vm: InitiativeTabStripVM) = vm.revision.val = vm.revision.val + 1

proc initiativeIndex(vm: InitiativeTabStripVM; id: string): int =
  for i, initiative in vm.initiatives:
    if initiative.id == id: return i
  -1

proc inInitiativeTab(vm: InitiativeTabStripVM; s: FleetSession): bool =
  ## A session launched for an initiative this bar has a tab for is shown
  ## inside that tab; any other session gets a tab of its own.
  s.planId.len > 0 and vm.initiativeIndex(s.planId) >= 0

proc hasOwnTab(vm: InitiativeTabStripVM; s: FleetSession): bool =
  ## An open session shown in no initiative's tab has a tab of its own.
  s.id in vm.openIds and not vm.inInitiativeTab(s)

proc firstTabKey(vm: InitiativeTabStripVM): string =
  if vm.initiatives.len > 0: return initiativeKey(vm.initiatives[0].id)
  for s in vm.directory.sessions:
    if vm.hasOwnTab(s): return sessionKey(s.id)
  ""

proc draws(vm: InitiativeTabStripVM; key: string): bool =
  ## Whether the bar has a tab under `key` (`initiative:<id>` or
  ## `session:<id>`).
  if key.startsWith("initiative:"):
    vm.initiativeIndex(key["initiative:".len .. ^1]) >= 0
  elif key.startsWith("session:"):
    let at = vm.directory.find(key["session:".len .. ^1])
    at >= 0 and vm.hasOwnTab(vm.directory.sessions[at])
  else: false

proc feeds*(vm: InitiativeTabStripVM): SourceFeeds =
  ## The bar's subscriptions to its source (`frames`, `resumes`,
  ## `recordings`, `progress`, `resets`).
  vm.feeds

proc openOwn(vm: InitiativeTabStripVM) =
  ## The sessions this front-end started are open as tabs on their own.
  for s in vm.directory.sessions:
    if s.originFrontEnd == OwnFrontEnd and s.id notin vm.openIds:
      vm.openIds.add s.id

proc applyRecording*(vm: InitiativeTabStripVM; event: RecordingEvent): bool
proc applyProgress*(vm: InitiativeTabStripVM; event: ProgressEvent): bool
proc restart*(vm: InitiativeTabStripVM)

proc keepAnActiveTab(vm: InitiativeTabStripVM) =
  ## The bar's one rule for its active tab, followed whichever way its tabs
  ## came (a load's answer or a frame), so a bar that followed the source
  ## and one loaded at the same moment show the same active tab: once both
  ## loads have answered (`state` reads `asReady`, derived from the loads;
  ## current inside the batch that settles), the first tab is active when
  ## no tab is -- none was chosen yet, or the chosen one has gone ("" while
  ## the bar has no tab).
  if vm.state.val == asReady and not vm.draws(vm.activeTab.val):
    vm.activeTab.val = vm.firstTabKey

proc settle(vm: InitiativeTabStripVM) =
  ## Called as each load answers or fails: the bar moves, and once both
  ## have answered it has an active tab (`keepAnActiveTab`).
  vm.keepAnActiveTab()
  vm.bump()

proc loadOwn(vm: InitiativeTabStripVM) =
  ## Everything a load does but the listing's part: starts the readiness
  ## marks, subscribes to the recordings and progress events (replacing
  ## earlier subscriptions) and asks for the initiatives. After a source's
  ## reset the listing asks once for all its readers.
  vm.readiness.beginLoad()
  let target = vm
  vm.feeds.recordings.openRecordings(vm.source, proc(event: RecordingEvent): bool =
    target.applyRecording(event))
  vm.feeds.progress.openProgress(vm.source, proc(event: ProgressEvent): bool =
    target.applyProgress(event))
  if untrack(proc(): bool = vm.loaded.val):
    vm.plans.refresh(pending = true)
  else:
    vm.loaded.val = true

proc load*(vm: InitiativeTabStripVM) =
  ## Reads the sessions and the initiatives; the sessions this front-end
  ## started are open, and the first tab is active when none is. Subscribes
  ## to the recordings and progress events first, and the listing to the
  ## frames, resumes and resets before it asks, replacing earlier
  ## subscriptions; the bar's first load joins the listing's latest answer
  ## or load, a later one asks again (see `fleet_listing.nim`). A load while
  ## one is out replaces it: an answer for the earlier one moves nothing.
  ## Each load starts the readiness marks again.
  vm.loadOwn()
  vm.shared.join(vm.reader)

proc itemOf(vm: InitiativeTabStripVM; session: FleetSession): SessionItem =
  result = sessionItemOf(session, vm.nowMs, vm.policy)
  if result.initiativeTitle.len == 0 and session.planId.len > 0:
    let at = vm.initiativeIndex(session.planId)
    if at >= 0: result.initiativeTitle = vm.initiatives[at].title

proc sessionsOf*(vm: InitiativeTabStripVM; initiativeId: string): seq[SessionItem] =
  ## Tracked: an initiative's sessions in launch order.
  discard vm.revision.val
  for s in vm.directory.sessions:
    if s.planId == initiativeId: result.add vm.itemOf(s)

proc stateOf*(vm: InitiativeTabStripVM; initiative: Initiative): InitiativeState =
  var attentions: seq[SessionAttention]
  for s in vm.directory.sessions:
    if s.planId == initiative.id: attentions.add s.attentionOf(vm.policy.status)
  let s = initiative.progress.summary
  initiativeStateOf(attentions, statusCounts(initiative.progress)[mscBlocked],
                    planDone(s.completedMilestones, s.totalMilestones))

proc tabs*(vm: InitiativeTabStripVM): seq[StripTab] =
  ## Tracked: initiative tabs in the server's order, then the open sessions
  ## launched for no initiative, in launch order.
  discard vm.revision.val
  let active = vm.activeTab.val
  for initiative in vm.initiatives:
    let p = initiative.progress.summary
    let state = vm.stateOf(initiative)
    let progress = $p.completedMilestones & "/" & $p.totalMilestones
    result.add StripTab(kind: stkInitiative, id: initiative.id,
      title: initiative.title, progressText: progress, state: state,
      pie: pieOf(state, p),
      tooltip: initiative.title & "\n" & stateWord(state) & " \xC2\xB7 " &
        progress & " milestones",
      active: active == initiativeKey(initiative.id))
  for s in vm.directory.sessions:
    if vm.hasOwnTab(s):
      let item = vm.itemOf(s)
      result.add StripTab(kind: stkSession, id: s.id, title: item.title,
                          session: item, pie: item.pie, tooltip: item.tooltip,
                          active: active == sessionKey(s.id))

proc compact*(vm: InitiativeTabStripVM): bool =
  ## A narrow bar: Previous/Next without the position, auto-switch as
  ## `Auto: on|off`, and `[N]` for the sessions started elsewhere.
  let w = vm.stripWidth.val
  w > 0 and w < vm.compactBelow

proc stacked*(vm: InitiativeTabStripVM): bool =
  ## A bar too narrow for the controls beside a tab: they take a line of
  ## their own under the tabs (the bar grows), so "+" stays in view.
  let w = vm.stripWidth.val
  w > 0 and w < vm.stackedBelow

proc singleLine*(vm: InitiativeTabStripVM): SingleLineLayout =
  ## Tracked: which tabs the bar draws and which go to its overflow menu;
  ## the active tab is always drawn.
  let tabs = vm.tabs
  var active = 0
  for i, tab in tabs:
    if tab.active: active = i
  # The controls share the tabs' line unless the bar is stacked (then only
  # the overflow chip does); the active tab is wider by its recording
  # buttons.
  let controls =
    if vm.stacked: vm.stackedControlsWidth
    elif vm.compact: vm.compactControlsWidth
    else: vm.controlsWidth
  let extra = if vm.compact: vm.compactActiveTabExtra else: vm.activeTabExtra
  let capacity = singleLineCapacity(vm.stripWidth.val, vm.tabMinWidth, vm.tabGap,
                                    controls + extra)
  singleLineLayout(tabs.len, active, capacity)

proc elsewhere*(vm: InitiativeTabStripVM): seq[ElsewhereSession] =
  ## Tracked: the sessions started on another front-end that no tab shows
  ## yet, newest first, each with its initiative's title ("" for none). A
  ## session of an initiative is among them until it is brought into view
  ## (inside its initiative's tab); its initiative's popup lists it anyway.
  discard vm.revision.val
  for i in countdown(vm.directory.sessions.high, 0):
    let s = vm.directory.sessions[i]
    if s.id notin vm.openIds:
      let item = vm.itemOf(s)
      result.add ElsewhereSession(item: item, initiativeTitle: item.initiativeTitle)

proc elsewhereCount*(vm: InitiativeTabStripVM): int =
  ## Tracked: how many sessions wait to be brought into view (the badge).
  vm.elsewhere.len

proc elsewhereLabel*(vm: InitiativeTabStripVM): string =
  ## `Agent Harbor sessions` (`session` for one; the product name as it is
  ## written): the words beside the
  ## count; "" when there are none (the item is hidden).
  let n = vm.elsewhereCount
  if n == 0: "" elif n == 1: "Agent Harbor session" else: "Agent Harbor sessions"

proc elsewhereTooltip*(vm: InitiativeTabStripVM): string =
  ## `5 Agent Harbor sessions started elsewhere: choose one to open it`.
  let n = vm.elsewhereCount
  if n == 0: "" else: $n & " " & vm.elsewhereLabel &
    " started elsewhere: choose one to open it"

proc activate*(vm: InitiativeTabStripVM; key: string): bool =
  if vm.activeTab.val == key: return false
  vm.activeTab.val = key
  vm.elsewhereOpen.val = false
  vm.overflowOpen.val = false
  true

proc showSession*(vm: InitiativeTabStripVM; sessionId: string): bool =
  ## Brings a session into view: its initiative's tab with it selected, or
  ## its own tab (opened if it was not).
  let at = vm.directory.find(sessionId)
  if at < 0: return false
  let s = vm.directory.sessions[at]
  if sessionId notin vm.openIds: vm.openIds.add sessionId
  if vm.inInitiativeTab(s):
    vm.selectedSession[s.planId] = sessionId
    discard vm.activate(initiativeKey(s.planId))
  else:
    discard vm.activate(sessionKey(sessionId))
  vm.bump()
  true

proc openSession*(vm: InitiativeTabStripVM; sessionId: string): bool =
  ## Chosen from the sessions started elsewhere: brought into view, as a
  ## tab of its own or inside its initiative's tab.
  vm.showSession(sessionId)

proc selectedSessionOf*(vm: InitiativeTabStripVM; initiativeId: string): string =
  discard vm.revision.val
  vm.selectedSession.getOrDefault(initiativeId, "")

proc activeSessionId*(vm: InitiativeTabStripVM): string =
  ## The session in view: a session tab's, or the session selected inside
  ## the active initiative tab.
  let key = vm.activeTab.val
  if key.startsWith("session:"): key["session:".len .. ^1]
  elif key.startsWith("initiative:"):
    vm.selectedSession.getOrDefault(key["initiative:".len .. ^1], "")
  else: ""

proc inboxCount*(vm: InitiativeTabStripVM): int =
  discard vm.revision.val
  inboxOrder(vm.directory.sessions, vm.policy.status).len

proc inboxPosition*(vm: InitiativeTabStripVM): string =
  ## `2 of 5` while the session in view is waiting; `5 waiting` otherwise;
  ## "" for an empty inbox.
  discard vm.revision.val
  let order = inboxOrder(vm.directory.sessions, vm.policy.status)
  if order.len == 0: return ""
  let current = vm.directory.find(vm.activeSessionId)
  for i, item in order:
    if item == current: return $(i + 1) & " of " & $order.len
  $order.len & " waiting"

proc stepInbox*(vm: InitiativeTabStripVM; delta: int): bool =
  ## Previous (`-1`) / Next (`+1`): the waiting session before or after the
  ## one in view, shown as `showSession` shows it.
  let order = inboxOrder(vm.directory.sessions, vm.policy.status)
  let next = inboxStep(order, vm.directory.find(vm.activeSessionId), delta)
  if next < 0: return false
  vm.showSession(vm.directory.sessions[next].id)

proc waitingInView(vm: InitiativeTabStripVM): bool =
  let inView = vm.directory.find(vm.activeSessionId)
  inView >= 0 and
    vm.directory.sessions[inView].attentionOf(vm.policy.status) in {saNeedsInput, saIdle}

proc afterChange(vm: InitiativeTabStripVM; wasWaiting: bool) =
  ## With auto-switch on, the session in view that stopped waiting (its
  ## instruction arrived) hands the view to the next waiting one.
  vm.bump()
  if vm.autoSwitch.val and wasWaiting and not vm.waitingInView:
    discard vm.stepInbox(1)

proc applyFleetFrame*(vm: InitiativeTabStripVM; frame: FleetFrame): bool =
  ## A fleet frame from the source: a lifecycle frame, a session's listing
  ## entry (a session this front-end started opens as a tab), or one of a
  ## session's events (it starts or stops waiting on a question). With
  ## auto-switch on, the session in view that stopped waiting hands the view
  ## on. Then the active tab follows the rule a load follows
  ## (`keepAnActiveTab`): a tab the frame brings into a bar with no active
  ## tab is active, and when the frame takes the active tab away the first
  ## tab is. True when the bar changed.
  let wasWaiting = vm.waitingInView
  if not vm.directory.followFrame(vm.nowMs, frame): return false
  vm.openOwn()
  vm.afterChange(wasWaiting)
  vm.keepAnActiveTab()
  true

proc applyFrame*(vm: InitiativeTabStripVM; frame: LifecycleFrame) =
  ## A lifecycle frame from the live feed.
  discard vm.applyFleetFrame(lifecycleFrame(frame))

proc markResumed*(vm: InitiativeTabStripVM; sessionId: string; atMs = 0'i64) =
  ## The operator's instruction reached a waiting session (a live source
  ## learns this from the session's events; a source delivers it as a
  ## `ResumeEvent`): it no longer waits. `atMs`, when given, is when.
  let wasWaiting = vm.waitingInView
  if vm.directory.resumeSession(sessionId, atMs):
    vm.nowMs = max(vm.nowMs, atMs)
    vm.afterChange(wasWaiting)

proc setRecordings*(vm: InitiativeTabStripVM; initiativeId: string;
                    entries: seq[RecordingEntry]; activeId = "") =
  ## The recordings the host has loaded for an initiative (CodeTracer's own
  ## state: its replays, not Agent Harbor's).
  vm.recordings[initiativeId] = entries
  let fromSource = vm.sourceRecordings.find(initiativeId)
  if fromSource >= 0: vm.sourceRecordings.delete(fromSource)
  vm.activeRecording[initiativeId] =
    if activeId.len > 0: activeId elif entries.len > 0: entries[0].id else: ""
  vm.bump()

proc applyRecording*(vm: InitiativeTabStripVM; event: RecordingEvent): bool =
  ## A recording of an initiative appeared or changed state, as the source
  ## delivers it (`recording_switcher.applyRecording`: a known id is
  ## replaced in place, a new one follows). The first recording an
  ## initiative gets is its active one; an appearing recording does not take
  ## the active place from another. True when the recordings changed.
  var entries = vm.recordings.getOrDefault(event.initiativeId, @[])
  if not entries.applyRecording(event.entry): return false
  vm.recordings[event.initiativeId] = entries
  if vm.activeRecording.getOrDefault(event.initiativeId, "").len == 0:
    vm.activeRecording[event.initiativeId] = entries[0].id
  if event.initiativeId notin vm.sourceRecordings:
    vm.sourceRecordings.add event.initiativeId
  vm.bump()
  true

proc applyProgress*(vm: InitiativeTabStripVM; event: ProgressEvent): bool =
  ## A progress event of an initiative the bar has a tab for (its `n/m`, its
  ## state, its popup), through nim-agents' `applyMilestoneStatus`. True when
  ## it changed the initiative.
  if not vm.initiatives.applyProgressEvent(event): return false
  vm.bump()
  true

proc restart*(vm: InitiativeTabStripVM) =
  ## Starts over, as after a source's reset: the sessions, the open tabs,
  ## the active tab, the sessions selected inside initiative tabs and the
  ## recordings the source delivered are dropped with the data they came
  ## from, as are an open popup, menu or overflow; the reader's settings
  ## (auto-switch, widths) and the host's own recordings stay. Then the bar
  ## loads again. (A source's reset reaches the bar through its listing,
  ## which starts every reader over and then asks once.)
  vm.startOver()
  vm.load()

proc startOver(vm: InitiativeTabStripVM) =
  vm.directory = initSessionDirectory()
  vm.initiatives = @[]
  vm.nowMs = 0
  vm.openIds = @[]
  vm.selectedSession.clear()
  for id in vm.sourceRecordings:
    vm.recordings.del id
    vm.activeRecording.del id
  vm.sourceRecordings = @[]
  vm.activeTab.val = ""
  vm.popupId.val = ""
  vm.elsewhereOpen.val = false
  vm.overflowOpen.val = false
  vm.bump()

proc selectRecording*(vm: InitiativeTabStripVM; initiativeId, recordingId: string): bool =
  for e in vm.recordings.getOrDefault(initiativeId, @[]):
    if e.id == recordingId:
      if vm.activeRecording.getOrDefault(initiativeId, "") == recordingId: return false
      vm.activeRecording[initiativeId] = recordingId
      vm.bump()
      return true
  false

proc recordingSlots*(vm: InitiativeTabStripVM): int =
  ## Tracked: how many recording buttons the active tab has room for; the
  ## rest are counted behind `+N`.
  if vm.compact: RecordingSlotsCompact else: RecordingSlots

proc recordingButtonsOf*(vm: InitiativeTabStripVM; initiativeId: string;
                         maxShown = -1): RecordingButtons =
  ## The active tab's recording buttons; `maxShown` defaults to
  ## `recordingSlots`, the room the bar's width leaves.
  discard vm.revision.val
  let slots = if maxShown < 0: vm.recordingSlots else: maxShown
  recordingButtons(vm.recordings.getOrDefault(initiativeId, @[]),
                   vm.activeRecording.getOrDefault(initiativeId, ""), slots)

proc popupOf*(vm: InitiativeTabStripVM; initiativeId: string): InitiativePopup =
  ## Tracked: the progress popup's content; an empty one for an unknown id.
  discard vm.revision.val
  let at = vm.initiativeIndex(initiativeId)
  if at < 0: return
  let initiative = vm.initiatives[at]
  let s = initiative.progress.summary
  result = InitiativePopup(
    id: initiative.id, title: initiative.title, state: vm.stateOf(initiative),
    headline: $s.completedMilestones & " of " & $s.totalMilestones &
      (if s.totalMilestones == 1: " milestone" else: " milestones") &
      " \xC2\xB7 " & $s.progressPercent & "%",
    statusCounts: statusCounts(initiative.progress),
    currentMilestone:
      if initiative.progress.currentMilestone.len == 0: ""
      elif s.currentMilestoneTitle.len > 0:
        initiative.progress.currentMilestone & ": " & s.currentMilestoneTitle
      else: initiative.progress.currentMilestone,
    executiveSummary: initiative.executiveSummary)
  result.sessions = vm.sessionsOf(initiativeId)
