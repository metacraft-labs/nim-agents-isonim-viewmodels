## `SessionTabStripVM`: the sessions family's TAB STRIP variant -- every
## Agent Harbor session an operator works with, from whichever front-end
## started it, as session tabs (the pattern of CodeTracer's own session tab
## strip: a label per tab, the active tab raised, a close control, "+" for a
## new tab). One viewmodel serves the strip's four layouts (`TabStripMode`):
##
## - `tsmSingleLine`: one row; tabs that do not fit go to an overflow menu,
##   the active tab is always kept visible (`singleLineLayout`);
## - `tsmMultiLine`: the row wraps onto as many lines as it needs
##   (`packTabRows`);
## - `tsmSidebar`: a vertical list, optionally grouped by initiative, which
##   can collapse to a rail of status marks;
## - `tsmDocked`: the same list as a panel in the layout.
##
## The order is the sessions' launch order (`tabStripSessionPolicy`): a tab
## never moves on its own, only when the operator moves it. The effective
## status separates an ended turn waiting for the next instruction ("idle")
## from a session blocked on a question ("needs input"); both policies are in
## nim-agents (`session_directory.nim`) and a host may pass the other.
##
## Reads through the data-source seam: `loadFleet` for the sessions,
## `loadInitiatives` for the initiatives' titles (an initiatives failure only
## loses the group titles; the strip still shows every session). Both loads
## are async values (`source_loads.nim`): `state` and `error` are derived
## from the listing's, a reload's answers replace older ones still out, and
## an answer that comes after the strip was disposed moves nothing.
## `readiness` records when each load's answer is shown (elements
## `session-tabs` and `session-tab-groups`), per `load`.
##
## It follows the source after the load, through the seam's subscriptions,
## which `load` opens first and disposing the viewmodel cancels: fleet frames
## (`subscribeFleetFrames`: a tab appears, changes state, starts or stops
## waiting on a question, goes away), resumes (`subscribeResumes`: the
## operator's input reached a waiting session), initiative progress events
## (`subscribeProgress`: a group's `n/m` and state) and resets
## (`subscribeResets`: the source started over, and so does the strip,
## `restart`). A source that only answers loads leaves the strip as loaded;
## `feeds` reports each subscription.
##
## **Which sessions are tabs** (`TabsRule`). In `tsEveryListed`, the
## prototypes' rule, every listed session is a tab. In `tsOpenedOnly`, the
## product's rule (operator decision, 2026-11-26: "only sessions the
## operator opens get a tab"), a session is a tab only once the operator
## opens it (`openSession`), and the tabs keep the order they were opened
## in; every other listed session is in the session list
## (`listedSessions`), the switcher they are opened from. Both read the one
## directory, so a session is a tab or listed, never both. Closing a tab
## returns its session to the list and stops nothing; a removed session
## leaves whichever it was in; a reset keeps the opened tabs.
##
## **The listing is a `FleetListing`** (`fleet_listing.nim`). Made over a
## source, the strip makes its own, in its own root, and ends it with
## itself; made over a listing (`newSessionTabStripVM(listing, …)`), it reads
## the one a host made for every surface it composes over that source (the
## initiative tab bar, the fleet list, the control center), and leaves it to
## the host. The listing asks the source, follows its frames, resumes and
## resets and hands each to the strip, which folds them into its own
## directory (its closes and moves stay its own); `feeds.frames`,
## `feeds.resumes` and `feeds.resets` are the listing's. `state` and `error`
## are the listing's load, `asIdle` until the strip's own first `load`.

import std/[algorithm, sequtils, strutils, tables]
import isonim/core/[signals, computation, owner, batch]
import isonim/viewmodel
import ./data_source
import ./session_items
import ./source_feed
import ./source_loads
import ./tab_layout
import ./fleet_listing

export data_source, session_items, source_feed, tab_layout, viewmodel, signals,
  computation, fleet_listing

type
  TabStripMode* = enum
    tsmSingleLine = "single-line"
    tsmMultiLine = "multi-line"
    tsmSidebar = "sidebar"
    tsmDocked = "docked"

  TabsRule* = enum
    ## Which listed sessions are tabs (see the module comment).
    tsEveryListed = "every-listed"
    tsOpenedOnly = "opened-only"

  SessionTabGroup* = object
    ## One initiative's tabs (`planId` "" for sessions launched for none):
    ## in the sidebar and docked layouts, a node of the initiatives tree.
    planId*: string
    title*: string
    counts*: array[SessionAttention, int]
    tabs*: seq[SessionItem]
    state*: InitiativeState     ## the initiative's state at a glance
    progressText*: string       ## `3/19` milestones; "" when unknown
    pie*: ProgressPie
      ## The initiative's indicator (`progress_pie`): its state and its
      ## milestones; unknown progress when its plan is not known.
    collapsed*: bool            ## the tree node is folded

  SessionTabStripVM* = ref object of ViewModel
    source: AgentHarborDataSource
    directory: SessionDirectory
    nowMs: int64
    initiativeTitles: Table[string, string]
    initiativeOrder: seq[string]
    initiativeProgress: Table[string, MilestoneFileProgress]
    collapsedPlans: seq[string]
    policy*: SessionPolicy
    tabsRule*: TabsRule
    opened: seq[string]
      ## `tsOpenedOnly`: the opened sessions' ids, in the order opened.
    openedRecords: Table[string, FleetSession]
      ## `tsOpenedOnly`: each opened session's record as the directory last
      ## held it, so its tab stays drawn while the directory does not hold
      ## it (older than the listing's newest page, or not yet reloaded after
      ## a reset). Only a removal frame or closing the tab drops it.
    serverTotal: int
      ## How many sessions the server had when the strip loaded (the
      ## listing's `total`), and how many the listing held: a source may
      ## read only the newest page of a large fleet.
    loadedCount: int
    heldListed: seq[SessionItem]
      ## `tsOpenedOnly`, after a reset and until the reloaded listing
      ## answers: the session list as it was before the reset. The list,
      ## and the count a host's top-bar item shows from it, keep their last
      ## entries through the reload instead of going empty (operator
      ## decision 20 (a), 2026-12-09; the calm in-place loading rule).
    holdingListed: bool
    revision*: Signal[int]
    state*: Memo[AsyncState]
      ## The listing's load: `asIdle` before `load`, `asLoading` while it is
      ## out (a reload too), `asReady`, `asError` with `error`. The
      ## initiatives' load has no state of its own: a failure only loses the
      ## group titles.
    error*: Memo[string]
    mode*: Signal[TabStripMode]
    activeId*: Signal[string]
    focusedPlan*: Signal[string]
      ## The initiative whose tabs are highlighted ("" for none).
    grouped*: Signal[bool]
      ## Sidebar and docked layouts group tabs by initiative.
    collapsed*: Signal[bool]
      ## The sidebar shows only status marks.
    overflowOpen*: Signal[bool]
    stripWidthPx*: Signal[int]
      ## The width the single-line strip has, as the renderer measured it,
      ## in the renderer's unit (0: unknown, every tab is drawn).
    tabMinWidth*: int
      ## A tab's narrowest in that unit (`TabMinWidthPx` on the web; a
      ## terminal front-end sets cells).
    tabGap*: int
      ## The space between two tabs, in that unit (`TabGapPx` on the web).
    tabControlsWidth*: int
      ## The overflow and "+" controls together, in that unit.
    activeTabExtra*: int
      ## How much wider than `tabMinWidth` the active tab is drawn.
    loaded: Signal[bool]
      ## True from the first `load`: the initiatives' question is asked and
      ## the strip reads its listing.
    plans: AsyncValue[seq[Initiative]]
    shared: FleetListing
      ## The listing the sessions come from: the strip's own, or a host's.
    reader: ListingReader
      ## The strip as one of the listing's readers.
    readiness*: ReadinessMarks
      ## Per `load`: `session-tabs` (the listing's sessions) and
      ## `session-tab-groups` (the initiatives' titles) are shown.
    feeds: SourceFeeds
      ## The listing's frames, resumes and resets, and the strip's own
      ## progress feed (`readerFeeds`).

# ---------------------------------------------------------------------------
# The viewmodel
# ---------------------------------------------------------------------------

proc bump(vm: SessionTabStripVM)
proc keepActiveATab(vm: SessionTabStripVM)
proc applyFleetFrame*(vm: SessionTabStripVM; frame: FleetFrame): bool
proc resume*(vm: SessionTabStripVM; event: ResumeEvent): bool
proc startOver(vm: SessionTabStripVM)
proc listedSessions*(vm: SessionTabStripVM): seq[SessionItem]
proc loadOwn(vm: SessionTabStripVM)

proc listingReaderOf(vm: SessionTabStripVM): ListingReader =
  ## The strip as a reader of its listing. A procedure of its own, so the
  ## hooks' closures hold the strip and nothing else of its constructor.
  let target = vm
  newListingReader(
    answered = proc(snapshot: FleetSnapshot) =
      target.nowMs = snapshot.capturedAtMs
      target.directory.replaceAll(snapshot.sessions)
      target.holdingListed = false
      target.heldListed = @[]
      target.loadedCount = target.directory.len
      target.serverTotal = max(snapshot.total, target.loadedCount)
      target.keepActiveATab()
      target.bump(),
    failed = nil,   # the failure is the listing's `state` and `error`
    frame = proc(frame: FleetFrame): bool = target.applyFleetFrame(frame),
    resumed = proc(event: ResumeEvent): bool = target.resume(event),
    reset = proc() =
      target.startOver()
      target.loadOwn(),
    marks = vm.readiness, element = "session-tabs")

proc buildSessionTabStripVM(source: AgentHarborDataSource; given: FleetListing;
                            mode: TabStripMode; policy: SessionPolicy;
                            tabs: TabsRule): SessionTabStripVM =
  withViewModel proc(dispose: proc()): SessionTabStripVM =
    # Over a source, the strip's own listing, made in its root so it ends
    # with the strip; over a listing, the host's, which it never ends.
    let shared = if given.isNil: newFleetListing(source) else: given
    let own = newSourceFeeds()
    let vm = SessionTabStripVM(
      source: shared.source, directory: initSessionDirectory(), policy: policy,
      tabsRule: tabs, feeds: shared.readerFeeds(own), shared: shared,
      initiativeTitles: initTable[string, string](),
      revision: createSignal(0), mode: createSignal(mode),
      activeId: createSignal(""), focusedPlan: createSignal(""),
      grouped: createSignal(mode in {tsmSidebar, tsmDocked}),
      collapsed: createSignal(false), overflowOpen: createSignal(false),
      stripWidthPx: createSignal(0), tabMinWidth: TabMinWidthPx,
      tabGap: TabGapPx, tabControlsWidth: TabStripButtonsPx,
      activeTabExtra: ActiveTabExtraPx, loaded: createSignal(false),
      readiness: newReadinessMarks("agent-harbor:"))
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
    # The initiatives first, as the strip always asked: their titles name
    # the groups the listing's sessions fall in.
    vm.plans = createSourceLoad[AgentHarborDataSource, seq[Initiative]](
      asked,
      proc(source: AgentHarborDataSource; done: InitiativesCallback) =
        source.loadInitiatives(done),
      proc(source: AgentHarborDataSource; initiatives: seq[Initiative]) =
        target.initiativeTitles.clear()
        target.initiativeOrder.setLen 0
        target.initiativeProgress.clear()
        for initiative in initiatives:
          target.initiativeTitles[initiative.id] = initiative.title
          target.initiativeOrder.add initiative.id
          target.initiativeProgress[initiative.id] = initiative.progress
        target.bump(),
      vm.readiness, "session-tab-groups")
    vm.state = createMemo(proc(): AsyncState =
      if target.loaded.val: shared.state else: asIdle)
    vm.error = createMemo(proc(): string =
      if target.loaded.val: shared.error else: "")
    vm

proc newSessionTabStripVM*(source: AgentHarborDataSource;
                           mode = tsmSingleLine;
                           policy = tabStripSessionPolicy();
                           tabs = tsEveryListed): SessionTabStripVM =
  ## The strip over `source`, with a listing of its own that ends with it.
  ## Nothing is loaded until `load`. `tabs` says which listed sessions are
  ## tabs; the product passes `tsOpenedOnly`.
  buildSessionTabStripVM(source, nil, mode, policy, tabs)

proc newSessionTabStripVM*(listing: FleetListing;
                           mode = tsmSingleLine;
                           policy = tabStripSessionPolicy();
                           tabs = tsEveryListed): SessionTabStripVM =
  ## The strip over a host's `listing` (and its source), shared with the
  ## other surfaces the host composes over it; the host ends the listing.
  ## Otherwise as the constructor over a source.
  buildSessionTabStripVM(listing.source, listing, mode, policy, tabs)

proc listing*(vm: SessionTabStripVM): FleetListing =
  ## The listing the sessions come from.
  vm.shared

proc sourceLabel*(vm: SessionTabStripVM): string =
  if vm.source.isNil: "" else: vm.source.label

proc bump(vm: SessionTabStripVM) =
  vm.revision.val = vm.revision.val + 1

proc feeds*(vm: SessionTabStripVM): SourceFeeds =
  ## The strip's subscriptions to its source (`frames`, `resumes`,
  ## `progress`, `resets`).
  vm.feeds

proc tabs*(vm: SessionTabStripVM): seq[SessionItem]
proc activate*(vm: SessionTabStripVM; id: string): bool

proc isTab(vm: SessionTabStripVM; id: string): bool =
  case vm.tabsRule
  of tsEveryListed: vm.directory.find(id) >= 0
  of tsOpenedOnly: id in vm.opened

proc keepActiveATab(vm: SessionTabStripVM) =
  ## When the active session is no tab any more, the first tab becomes
  ## active (in `tsEveryListed`, the first listed session, as before).
  if vm.isTab(vm.activeId.val): return
  case vm.tabsRule
  of tsEveryListed:
    vm.activeId.val =
      if vm.directory.len > 0: vm.directory.sessions[0].id else: ""
  of tsOpenedOnly:
    vm.activeId.val = if vm.opened.len > 0: vm.opened[0] else: ""

proc applyProgress*(vm: SessionTabStripVM; event: ProgressEvent): bool
proc restart*(vm: SessionTabStripVM)

proc loadOwn(vm: SessionTabStripVM) =
  ## Everything a load does but the listing's part: starts the readiness
  ## marks, subscribes to the progress events (replacing an earlier
  ## subscription) and asks for the initiatives. After a source's reset the
  ## listing asks once for all its readers.
  vm.readiness.beginLoad()
  let target = vm
  vm.feeds.progress.openProgress(vm.source, proc(event: ProgressEvent): bool =
    target.applyProgress(event))
  if untrack(proc(): bool = vm.loaded.val):
    vm.plans.refresh(pending = true)
  else:
    vm.loaded.val = true

proc load*(vm: SessionTabStripVM) =
  ## Reads the sessions and the initiatives. The first session becomes active
  ## when none is. Subscribes to the progress events first, and the listing
  ## to the frames, resumes and resets before it asks; the strip's first
  ## load joins the listing's latest answer or load, a later one asks again
  ## (see `fleet_listing.nim`). A load while one is out replaces it, and
  ## starts its readiness marks again.
  vm.loadOwn()
  vm.shared.join(vm.reader)

proc applyFleetFrame*(vm: SessionTabStripVM; frame: FleetFrame): bool =
  ## A fleet frame from the source: a lifecycle frame (a session appears as
  ## a new tab at the end, changes status in place, or its tab goes away), a
  ## session's listing entry (a new tab's title, origin and initiative), or
  ## one of a session's events (it starts or stops waiting on a question).
  ## True when the strip changed.
  # A removed session's tab goes with it; were it listed again, it would be
  # listed, not opened. Only the session the frame removes: an opened session
  # the directory does not hold (older than the listing's newest page, or not
  # yet reloaded after a reset) keeps its tab. Handled before the directory
  # folds the frame, which ignores a removal of a session it does not hold.
  var closedTab = false
  if vm.tabsRule == tsOpenedOnly and frame.kind == ffLifecycle and
     frame.lifecycle.kind == "session_removed":
    let gone = frame.lifecycle.sessionId
    if gone in vm.opened:
      vm.opened.keepItIf(it != gone)
      vm.openedRecords.del(gone)
      closedTab = true
  if not vm.directory.followFrame(vm.nowMs, frame) and not closedTab:
    return false
  vm.keepActiveATab()
  vm.bump()
  true

proc applyFrame*(vm: SessionTabStripVM; frame: LifecycleFrame) =
  ## A lifecycle frame from the live feed: a session appears as a new tab at
  ## the end, changes status in place, or its tab goes away.
  discard vm.applyFleetFrame(lifecycleFrame(frame))

proc resume*(vm: SessionTabStripVM; event: ResumeEvent): bool =
  ## The operator's input reached a waiting session (nim-agents'
  ## `resumeSession`): it no longer waits and runs again. True when that
  ## changed it.
  if not vm.directory.resumeSession(event.sessionId, event.atMs): return false
  vm.nowMs = max(vm.nowMs, event.atMs)
  vm.bump()
  true

proc applyProgress*(vm: SessionTabStripVM; event: ProgressEvent): bool =
  ## A progress event of an initiative the strip groups by (its `n/m` and
  ## state), through nim-agents' `applyMilestoneStatus`. True when it changed
  ## the initiative; an unknown initiative or milestone changes nothing.
  if event.initiativeId notin vm.initiativeProgress: return false
  var progress = vm.initiativeProgress[event.initiativeId]
  if not progress.applyMilestoneStatus(event.milestoneId, event.status):
    return false
  vm.initiativeProgress[event.initiativeId] = progress
  vm.bump()
  true

proc restart*(vm: SessionTabStripVM) =
  ## Starts over, as after a source's reset: the tabs, their order and the
  ## active tab are dropped with the data they came from, as are the focus
  ## and an open overflow menu; the layout settings (mode, grouping, folded
  ## groups, widths) are the reader's and stay, and so are the tabs the
  ## operator opened (`tsOpenedOnly`). Then the strip loads again. (A
  ## source's reset reaches the strip through its listing, which starts
  ## every reader over and then asks once.)
  vm.startOver()
  vm.load()

proc startOver(vm: SessionTabStripVM) =
  if vm.tabsRule == tsOpenedOnly and not vm.holdingListed:
    # The list keeps its last entries until the reloaded listing answers.
    let target = vm
    vm.heldListed = untrack(proc(): seq[SessionItem] = target.listedSessions)
    vm.holdingListed = true
  vm.directory = initSessionDirectory()
  vm.serverTotal = 0
  vm.loadedCount = 0
  vm.nowMs = 0
  vm.activeId.val = ""
  vm.focusedPlan.val = ""
  vm.overflowOpen.val = false
  vm.bump()

proc itemOf(vm: SessionTabStripVM; session: FleetSession;
            active: string): SessionItem =
  result = sessionItemOf(session, vm.nowMs, vm.policy, session.id == active)
  if result.initiativeTitle.len == 0 and result.planId in vm.initiativeTitles:
    result.initiativeTitle = vm.initiativeTitles[result.planId]

proc itemAt(vm: SessionTabStripVM; i: int; active: string): SessionItem =
  result = sessionItemOf(vm.directory.sessions[i], vm.nowMs, vm.policy,
                         vm.directory.sessions[i].id == active)
  if result.initiativeTitle.len == 0 and result.planId in vm.initiativeTitles:
    result.initiativeTitle = vm.initiativeTitles[result.planId]

proc tabs*(vm: SessionTabStripVM): seq[SessionItem] =
  ## Tracked: every tab, in strip order, the active one marked. In
  ## `tsOpenedOnly` the strip order is the order the tabs were opened in.
  discard vm.revision.val
  let active = vm.activeId.val
  case vm.tabsRule
  of tsEveryListed:
    for i in orderedIndexes(vm.directory.sessions, vm.policy):
      result.add vm.itemAt(i, active)
  of tsOpenedOnly:
    for id in vm.opened:
      let i = vm.directory.find(id)
      if i >= 0:
        vm.openedRecords[id] = vm.directory.sessions[i]
        result.add vm.itemAt(i, active)
      elif id in vm.openedRecords:
        result.add vm.itemOf(vm.openedRecords[id], active)

proc liveFirstRank(session: FleetSession; policy: SessionPolicy): int =
  ## Where a session goes in the session list (CTF-M3 slice 3d, live-first):
  ## the sessions needing input, then the running ones, then the rest.
  case session.attentionOf(policy.status)
  of saNeedsInput: 0
  of saRunning: 1
  else: 2

proc listedSessions*(vm: SessionTabStripVM): seq[SessionItem] =
  ## Tracked: the session list, the switcher tabs are opened from: every
  ## listed session that is not a tab, live first -- the sessions needing
  ## input, then the running ones, then the rest -- each group in launch
  ## order. Always empty in `tsEveryListed`, where every listed session is a
  ## tab.
  discard vm.revision.val
  if vm.tabsRule == tsEveryListed: return
  if vm.holdingListed:
    # A reset's reload is out: the entries listed before it, less any the
    # operator has since opened.
    for item in vm.heldListed:
      if item.id notin vm.opened: result.add item
    return
  var ranked: seq[tuple[rank, at: int]]
  for i in orderedIndexes(vm.directory.sessions, vm.policy):
    if vm.directory.sessions[i].id notin vm.opened:
      ranked.add (liveFirstRank(vm.directory.sessions[i], vm.policy), i)
  # A stable sort by rank alone keeps launch order within each group.
  ranked.sort(proc(a, b: tuple[rank, at: int]): int = cmp(a.rank, b.rank))
  for r in ranked: result.add vm.itemAt(r.at, "")

proc partialListingNote*(vm: SessionTabStripVM): string =
  ## Tracked: `showing newest N of M` while the strip holds only the newest
  ## part of the server's sessions, "" when it holds them all. M is the
  ## server's total at the load, moved by the sessions the feed has added or
  ## removed since.
  discard vm.revision.val
  let shown = vm.directory.len
  let total = vm.serverTotal + (shown - vm.loadedCount)
  if total > shown: "showing newest " & $shown & " of " & $total else: ""

proc openSession*(vm: SessionTabStripVM; id: string): bool =
  ## Opens a listed session as a tab, at the end of the strip, and makes it
  ## active. True when a tab was opened; false for a session that is not
  ## listed, or one already a tab (which is made active).
  if vm.directory.find(id) < 0: return false
  if vm.isTab(id):
    discard vm.activate(id)
    return false
  vm.opened.add id
  vm.openedRecords[id] = vm.directory.sessions[vm.directory.find(id)]
  vm.activeId.val = id
  vm.overflowOpen.val = false
  vm.bump()
  true

proc activeIndex*(vm: SessionTabStripVM): int =
  for i, tab in vm.tabs:
    if tab.active: return i
  -1

proc groups*(vm: SessionTabStripVM): seq[SessionTabGroup] =
  ## Tracked: the tabs by initiative, in the initiatives' order, then those
  ## of no initiative. Ungrouped, one group holds every tab.
  let tabs = vm.tabs
  if not vm.grouped.val:
    var all = SessionTabGroup()
    for tab in tabs:
      inc all.counts[tab.attention]
      all.tabs.add tab
    return @[all]
  var order: seq[int]
  for i in 0 ..< tabs.len: order.add i
  var sessions: seq[FleetSession]
  for tab in tabs: sessions.add FleetSession(id: tab.id, planId: tab.planId)
  for group in groupByPlan(sessions, order, vm.initiativeOrder):
    var g = SessionTabGroup(planId: group.planId,
                            title: vm.initiativeTitles.getOrDefault(group.planId, ""))
    if g.planId.len == 0: g.title = "No initiative"
    for i in group.indexes:
      if g.title.len == 0: g.title = tabs[i].initiativeTitle
      inc g.counts[tabs[i].attention]
      g.tabs.add tabs[i]
    if g.title.len == 0: g.title = g.planId
    var attentions: seq[SessionAttention]
    for tab in g.tabs: attentions.add tab.attention
    var blocked = 0
    if g.planId in vm.initiativeProgress:
      let p = vm.initiativeProgress[g.planId]
      blocked = statusCounts(p)[mscBlocked]
      g.progressText = $p.summary.completedMilestones & "/" & $p.summary.totalMilestones
    var done = false
    if g.planId in vm.initiativeProgress:
      let s = vm.initiativeProgress[g.planId].summary
      done = planDone(s.completedMilestones, s.totalMilestones)
    g.state = initiativeStateOf(attentions, blocked, done)
    g.pie = pieOf(g.state, if g.planId in vm.initiativeProgress:
                             vm.initiativeProgress[g.planId].summary
                           else: MilestoneSummary())
    g.collapsed = g.planId in vm.collapsedPlans
    result.add g
  if vm.policy.order == soAttention:
    # A list read top to bottom: the initiative whose sessions need the
    # reader most comes first (the most urgent session decides; the
    # initiatives' own order breaks ties), and the sessions of no
    # initiative stay last.
    proc urgency(g: SessionTabGroup): int =
      result = high(int)
      for a in SessionAttention:
        if g.counts[a] > 0: return ord(a)
    var keyed: seq[(int, int, int)]
    for i, g in result:
      keyed.add ((if g.planId.len == 0: 1 else: 0), g.urgency, i)
    keyed.sort()
    var ordered: seq[SessionTabGroup]
    for k in keyed: ordered.add result[k[2]]
    result = ordered

proc toggleGroup*(vm: SessionTabStripVM; planId: string) =
  ## Folds or unfolds an initiative's node of the tree.
  let at = vm.collapsedPlans.find(planId)
  if at >= 0: vm.collapsedPlans.delete(at) else: vm.collapsedPlans.add planId
  vm.bump()

proc singleLine*(vm: SessionTabStripVM): SingleLineLayout =
  ## Tracked: which tabs the single-line strip draws and which overflow.
  singleLineLayout(vm.tabs.len, vm.activeIndex,
                   singleLineCapacity(vm.stripWidthPx.val, vm.tabMinWidth,
                                      vm.tabGap, vm.tabControlsWidth + vm.activeTabExtra))

proc counts*(vm: SessionTabStripVM): array[SessionAttention, int] =
  for tab in vm.tabs: inc result[tab.attention]

proc activate*(vm: SessionTabStripVM; id: string): bool =
  ## Makes the tab active; false for an unknown or already active tab.
  if not vm.isTab(id) or vm.activeId.val == id: return false
  vm.activeId.val = id
  vm.overflowOpen.val = false
  true

proc step*(vm: SessionTabStripVM; delta: int): bool =
  ## The next (`delta > 0`) or previous tab, wrapping; one tab does nothing.
  let tabs = vm.tabs
  if tabs.len < 2: return false
  let at = max(0, vm.activeIndex)
  vm.activate(tabs[(at + delta mod tabs.len + tabs.len) mod tabs.len].id)

proc close*(vm: SessionTabStripVM; id: string): bool =
  ## Closes a tab (the session goes on; closing only stops showing it). The
  ## next tab, else the previous, becomes active when the active one closes.
  ## In `tsOpenedOnly` the session goes back to the session list.
  if not vm.isTab(id): return false
  let tabs = vm.tabs
  var position = -1
  for i, tab in tabs:
    if tab.id == id: position = i
  if vm.activeId.val == id:
    vm.activeId.val =
      if tabs.len == 1: ""
      elif position + 1 < tabs.len: tabs[position + 1].id
      else: tabs[position - 1].id
  case vm.tabsRule
  of tsEveryListed:
    discard vm.directory.applyFrame(LifecycleFrame(event: "lifecycle",
      kind: "session_removed", sessionId: id))
  of tsOpenedOnly:
    vm.opened.delete(vm.opened.find(id))
    vm.openedRecords.del(id)
  vm.bump()
  true

proc move*(vm: SessionTabStripVM; id: string; toIndex: int): bool =
  ## Moves a tab to `toIndex` in the strip (the launch order is kept
  ## otherwise).
  if vm.tabsRule == tsOpenedOnly:
    let at = vm.opened.find(id)
    if at < 0 or toIndex < 0 or toIndex >= vm.opened.len: return false
    vm.opened.delete(at)
    vm.opened.insert(id, toIndex)
    vm.bump()
    return true
  if not vm.directory.moveSession(id, toIndex): return false
  vm.bump()
  true

proc focusInitiative*(vm: SessionTabStripVM; planId: string) =
  ## Highlights an initiative's tabs and activates its first one (selecting
  ## an initiative in the Initiatives panel); "" clears the focus.
  vm.focusedPlan.val = planId
  if planId.len == 0: return
  for tab in vm.tabs:
    if tab.planId == planId:
      discard vm.activate(tab.id)
      break

proc setMode*(vm: SessionTabStripVM; mode: TabStripMode) =
  vm.mode.val = mode
  vm.overflowOpen.val = false

proc toggleOverflow*(vm: SessionTabStripVM) =
  vm.overflowOpen.val = not vm.overflowOpen.val

proc isInFocus*(vm: SessionTabStripVM; tab: SessionItem): bool =
  let plan = vm.focusedPlan.val
  plan.len > 0 and tab.planId == plan

proc originsShown*(vm: SessionTabStripVM): seq[string] =
  ## The distinct front-ends of origin among the tabs, in first-seen order.
  for tab in vm.tabs:
    if tab.originLabel.len > 0 and tab.originLabel notin result:
      result.add tab.originLabel

proc summaryText*(vm: SessionTabStripVM): string =
  ## `22 sessions · 3 need input · 2 idle · 6 running · 1 queued · 4 ended`:
  ## the total, then each state that has sessions, in the words and order of
  ## the fleet's filters (needs input, running, queued, failed, ended), with
  ## `idle` after needs input where the policy keeps it apart. A state with
  ## no session is left out, so the parts add up to the total.
  let counts = vm.counts
  var total = 0
  for c in counts: total += c
  var parts = @[$total & (if total == 1: " session" else: " sessions")]
  if counts[saNeedsInput] > 0:
    parts.add $counts[saNeedsInput] & (if counts[saNeedsInput] == 1: " needs input" else: " need input")
  for (state, word) in [(saIdle, " idle"), (saRunning, " running"), (saQueued, " queued"),
                        (saFailed, " failed"), (saEnded, " ended")]:
    if counts[state] > 0: parts.add $counts[state] & word
  parts.join(" \xC2\xB7 ")
