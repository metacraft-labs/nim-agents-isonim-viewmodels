## `ControlCenterVM`: the control center, a front-end's full-window tab for
## launching tasks and initiatives and following every initiative at once
## (CodeTracer Agent-Harbor-Front-End "The control center"). A DASHBOARD
## pattern of two columns:
##
## - **Launch** (left): the omnibox composer's launch and initiative forms,
##   inline (`composer`, an `OmniboxComposerVM`). The operator says what is
##   started (`newTask`, `newInitiative`: the composer's `chooseIntent`) and
##   which initiative it is for (`chooseInitiative`, which makes that
##   initiative's manager the launch's destination); typing, the forms, their
##   validation and the delivery are the composer's, unchanged. Under the
##   form, Agent Harbor's answer to the last launch (`launchNotice`) and the
##   recent launches (`recent`).
## - **Overview** (right): every initiative as the Initiatives panel shows it
##   (`initiatives`, an `InitiativesVM` over the same source), and under it
##   the sessions that wait for the operator, in inbox order (`waiting`).
##
## **After a launch.** Once Agent Harbor answers a launch, the form is ready
## for the next one -- its field empty and the launch's own names (branch,
## session name; an initiative's goal and plan file) cleared, where and how
## to launch kept (on a failure, the instruction back in the field to try
## again), the form open -- and the answer stays under it
## (`launchNotice`) until the next launch. The control center sees the
## answer through the action source it hands the composer
## (`LaunchAnswers`, which passes every action through unchanged).
##
## **While a launch waits for Agent Harbor** (`launching`), the form is
## locked: what it launches is fixed (the composer ignores its edits and
## mode presses once sent), and `chooseInitiative` is refused, so the
## launch goes through the manager shown and the form says where it went.
##
## **A launch whose answer is lost** (the connection failed after it was
## sent, or no answer came within the write's timeout) ends the lock too:
## `Not confirmed: <reason>` under the form, the instruction back in the
## field, and `retry` (offered while the form still holds that launch,
## `canRetry`). Agent Harbor may have made the task, so the Retry -- like
## `Launch` pressed again on the unchanged form -- sends the same launch
## under the same request id (the `Idempotency-Key` the composer's tracker
## sends it with), and Agent Harbor answers for the task it made rather
## than making a second. A launch changed in the form is a new one.
##
## Narrow (`layoutFor`): one column, launching first.
##
## The waiting sessions are taken from the Initiatives panel's listing: the
## panel owns the listing's load and the fleet frames, resumes and resets
## that keep it current (`feeds` reports them), and the waiting list reads
## its sessions (`InitiativesVM.sessions`) rather than loading the listing
## again over the same source. So one `load` asks the source for the listing
## once, and a frame or a resume, from the source or handed to the control
## center (`applyFleetFrame`, `resume`), folds into the one set of sessions
## the panel's rows and the waiting list both show. A session launched from
## here joins its initiative's row, and the waiting list when it comes to
## wait, with the frame that introduces it; nothing is reloaded. The
## listing's load is the panel's async value: a reload's answer replaces an
## older one still out, and an answer that comes after the control center
## (and so its panel) was disposed moves nothing. `readiness` records when
## the waiting list is shown (element `waiting`), per load, by the same
## listing answer that marks the panel's own (`initiatives.readiness`).
##
## Made over a source, the control center's panel makes a listing of its own;
## made over a host's listing (`newControlCenterVM(listing, …)`), the panel
## reads that one, which the host shares with the tab strips and the fleet
## list it composes over the same source, so the source is asked once for
## all of them (`fleet_listing.nim`).
##
## The keys walk the waiting list (`moveFocus`: the next or previous row,
## wrapping; the first or last when none is focused) and `openFocused` opens
## the row they are on.
##
## Opening a waiting session publishes it on `requestedSession` (with
## `requests` moving each time), which a host turns into activating, or
## opening, the session's tab. An accepted launch does the same with the
## first session its answer names (`ActionReceipt.sessionIds`): it adds no
## line under the form, its session opens as a tab.
##
## Each waiting row carries its session's progress pie (`progress_pie`) and
## the pie's words; a front-end draws the words, and the pie where it draws
## pies.

import isonim/core/[signals, computation, owner]
from isonim/core/batch import untrack
import isonim/viewmodel
import nim_agents/control_center
import ./action_tracker
import ./data_source
import ./source_feed
import ./source_loads
import ./session_items
import ./initiatives_vm
import ./omnibox_composer_vm
import ./instruction_router

export control_center, initiatives_vm, omnibox_composer_vm, session_items

const
  ControlCenterNarrowBelow* = 720
    ## The width below which the control center is one column, in pixels
    ## (the web, GPUI). A terminal sets `narrowBelow` in cells.
  NoInitiativeManagerLabel* = "Agent Harbor"
    ## The destination of a launch for no initiative: the server starts the
    ## session itself.

type
  LaunchAnswers = ref object of AgentHarborDataSource
    ## The composer's action source: every action goes to `inner`, and
    ## `answered` hears each answer after the composer applied it.
    inner: AgentHarborDataSource
    sent: proc()
      ## Hears each action as the composer sends it, before the answer.
    answered: proc(answer: DataResult[ActionReceipt])

  WaitingRow* = object
    ## One session that waits for the operator.
    item*: SessionItem
      ## Its title, state, why it waits, its initiative, age and pie.
    words*: string
      ## Its pie's words (`needs input, progress unknown`): its accessible
      ## name.

  InitiativeChoice* = object
    ## An initiative a launch can be for.
    id*: string        ## "" for no initiative
    title*: string
    chosen*: bool

  ControlCenterVM* = ref object of ViewModel
    initiatives*: InitiativesVM
      ## The Initiatives panel; it also owns the listing the waiting
      ## sessions are taken from.
    composer*: OmniboxComposerVM
    policy*: SessionPolicy
      ## How the waiting rows read the panel's sessions.
    readiness*: ReadinessMarks
      ## Per load of the waiting list: `waiting` is shown.
    narrowBelow*: int
    revision*: Signal[int]
      ## Moves whenever the waiting sessions change: the panel's
      ## `sessionsRevision`, the same signal.
    launchFor*: Signal[string]
      ## The initiative the next launch is for; "" for none.
    focused*: Signal[string]
      ## The waiting session the keys are on (`Down` / `Up` move it, `Enter`
      ## opens it); "" before the first move.
    requestedSession*: Signal[string]
    requests*: Signal[int]
    lastNotice: Signal[tuple[line: string, failed, lost: bool]]
      ## Agent Harbor's answer to the last launch, kept under the form for
      ## the next one (`lost`: no answer came back, `Not confirmed`).

method submitAction*(source: LaunchAnswers; action: OperatorAction;
                     done: ActionCallback; idempotencyKey: string) =
  let after = source.answered
  if source.sent != nil: source.sent()
  source.inner.submitAction(action, proc(answer: DataResult[ActionReceipt]) =
    done(answer)
    if after != nil: after(answer), idempotencyKey)

method submitAction*(source: LaunchAnswers; action: OperatorAction;
                     done: ActionCallback) =
  source.submitAction(action, done, "")

proc launching*(vm: ControlCenterVM): bool
proc openSession*(vm: ControlCenterVM; id: string)

proc launchTargets(title, manager: string): seq[RouteTarget] =
  ## What a launch from the control center can reach: the manager it goes
  ## through, and neither a session (the tab is no session's window) nor a
  ## UI action (it performs none).
  @[RouteTarget(kind: tkSession, available: false,
                unavailableReason: "The control center has no agent session"),
    RouteTarget(kind: tkManager, id: manager,
                label: (if title.len > 0: managerLabel(title) else: NoInitiativeManagerLabel),
                available: true),
    RouteTarget(kind: tkUiAction, available: false,
                unavailableReason: "The control center performs no UI actions")]

proc buildControlCenterVM(source: AgentHarborDataSource; listing: FleetListing;
                          router: InstructionRouter; actions: AgentHarborDataSource;
                          planDate: string; narrowBelow: int;
                          policy: SessionPolicy): ControlCenterVM =
  withViewModel proc(disposeRoot: proc()): ControlCenterVM =
    let vm = ControlCenterVM(policy: policy, narrowBelow: narrowBelow,
      launchFor: createSignal(""), focused: createSignal(""),
      requestedSession: createSignal(""), requests: createSignal(0),
      lastNotice: createSignal((line: "", failed: false, lost: false)),
      readiness: newReadinessMarks("agent-harbor:"))
    vm.initiatives =
      if listing.isNil: newInitiativesVM(source) else: newInitiativesVM(listing)
    # The waiting list reads the panel's listing: its sessions move with the
    # panel's, and the answer that shows them marks `waiting` too.
    vm.revision = vm.initiatives.sessionsRevision
    vm.initiatives.markSessionsShown(vm.readiness, "waiting")
    let answers = LaunchAnswers(label: actions.label, inner: actions)
    vm.composer = newOmniboxComposerVM(router, answers, launchTargets("", ""),
                                       planDate = planDate)
    let target = vm
    answers.sent = proc() =
      # A launch on its way: its form stays open, locked, so the operator
      # sees what is being launched until Agent Harbor answers (the
      # composer folds a sent form; the control center keeps it).
      if target.launching: target.composer.optionsOpen.val = true
    answers.answered = proc(answer: DataResult[ActionReceipt]) =
      # The launch answered: keep the answer under the form and make the
      # form ready for the next one (the instruction kept on a failure).
      let d = target.composer.draft
      if d.phase notin {cpSent, cpSendFailed} or d.sentIntent == riInstruct: return
      var (line, failed, pending) = launchLine(ComposerRecord(text: d.sentText,
        intent: d.sentIntent, deliveries: d.deliveries))
      if pending: return
      # Sent, and its answer lost: not a refusal. Agent Harbor may have
      # made it; the form holds it for its Retry.
      let lost = failed and target.composer.notConfirmed(d.deliveries[0].target)
      if lost: line = notConfirmedText(d.deliveries[0].error)
      target.lastNotice.val = (line: line, failed: failed, lost: lost)
      target.composer.setText(if failed: d.sentText else: "")
      if not failed:
        # What named the launch just made goes with it (its branch, its
        # session's name, an initiative's goal and plan file); where and how
        # to launch stays for the next one.
        var o = target.composer.launch
        o.branch = ""
        o.sessionName = ""
        target.composer.updateLaunch(o)
        var f = target.composer.initiative
        f.goal = ""
        f.planPath = ""
        target.composer.updateInitiative(f)
      if answer.ok and d.sentIntent == riLaunchTask and
          answer.value.sessionIds.len > 0:
        # An accepted launch opens its session as a tab (the first it
        # names: a tab holding several is the host's to make).
        target.openSession(answer.value.sessionIds[0])
      target.composer.optionsOpen.val = true
    vm.composer.chooseIntent(riLaunchTask)
    vm.composer.open()
    onCleanup proc() =
      vm.initiatives.dispose()
      vm.composer.dispose()
    vm

proc newControlCenterVM*(source: AgentHarborDataSource; router: InstructionRouter;
                         actions: AgentHarborDataSource; planDate = "2026-01-01";
                         narrowBelow = ControlCenterNarrowBelow;
                         policy = tabStripSessionPolicy()): ControlCenterVM =
  ## The control center over `source` (the initiatives and the listing, both
  ## loaded by its Initiatives panel, whose listing is its own), sending
  ## launches through `actions` (the data source every delivery to Agent
  ## Harbor goes through; the same source in production). `router` is the
  ## composer's; the operator's chosen intent overrides its intent. The form
  ## starts on `New task` for no initiative. Nothing loads until `load`.
  buildControlCenterVM(source, nil, router, actions, planDate, narrowBelow, policy)

proc newControlCenterVM*(listing: FleetListing; router: InstructionRouter;
                         actions: AgentHarborDataSource; planDate = "2026-01-01";
                         narrowBelow = ControlCenterNarrowBelow;
                         policy = tabStripSessionPolicy()): ControlCenterVM =
  ## The control center over a host's `listing` and its source: its panel
  ## reads that listing, shared with the other surfaces the host composes
  ## over it, and the host ends it. Otherwise as the constructor over a
  ## source.
  buildControlCenterVM(listing.source, listing, router, actions, planDate,
                       narrowBelow, policy)

proc listing*(vm: ControlCenterVM): FleetListing =
  ## The listing the waiting sessions come from (its panel's).
  vm.initiatives.listing

# ---------------------------------------------------------------------------
# The sessions the waiting list follows
# ---------------------------------------------------------------------------

proc applyFleetFrame*(vm: ControlCenterVM; frame: FleetFrame): bool =
  ## A fleet frame from the source, folded into the panel's sessions, which
  ## the waiting list is taken from. True when it changed them.
  vm.initiatives.applyFleetFrame(frame)

proc resume*(vm: ControlCenterVM; event: ResumeEvent): bool =
  ## The operator's input reached a waiting session: it leaves the list (and
  ## the panel's row shows it running).
  vm.initiatives.resume(event)

proc feeds*(vm: ControlCenterVM): SourceFeeds =
  ## The subscriptions the waiting list follows (`frames`, `resumes`,
  ## `resets`): the Initiatives panel's, which owns the listing.
  vm.initiatives.feeds

proc load*(vm: ControlCenterVM) =
  ## Loads the Initiatives panel, and with it the listing the waiting
  ## sessions are taken from (the panel starts the waiting list's readiness
  ## marks with its own).
  vm.initiatives.load()

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

proc state*(vm: ControlCenterVM): AsyncState =
  ## Tracked: the overview's state, the initiatives' (loading, ready, error).
  vm.initiatives.state.val

proc error*(vm: ControlCenterVM): string =
  vm.initiatives.error.val

proc isEmptyFleet*(vm: ControlCenterVM): bool =
  ## Tracked: the initiatives answered, and there are none.
  vm.initiatives.state.val == asReady and vm.initiatives.rows.len == 0

proc layoutFor*(vm: ControlCenterVM; width: int): ControlCenterLayout =
  ## Two columns, or one (launch first) below `narrowBelow`.
  layoutFor(width, vm.narrowBelow)

proc waiting*(vm: ControlCenterVM): seq[WaitingRow] =
  ## Tracked: the sessions that wait for the operator, in inbox order (on a
  ## question first, then ended turns; the longest waiting first).
  discard vm.revision.val
  let sessions = vm.initiatives.sessions
  let nowMs = vm.initiatives.sessionsNowMs
  for i in inboxOrder(sessions, vm.policy.status):
    let session = sessions[i]
    var item = sessionItemOf(session, nowMs, vm.policy)
    if item.initiativeTitle.len == 0 and session.planId.len > 0:
      item.initiativeTitle = vm.initiatives.initiative(session.planId).title
    result.add WaitingRow(item: item, words: item.pie.label)

proc mode*(vm: ControlCenterVM): LaunchMode =
  ## Tracked: what the form starts, a task or an initiative.
  modeOf(vm.composer.chosenIntent)

proc launchChoices*(vm: ControlCenterVM): seq[InitiativeChoice] =
  ## Tracked: what a launch can be for: no initiative, then every initiative
  ## in the Initiatives panel's order.
  let chosen = vm.launchFor.val
  result.add InitiativeChoice(id: "", title: noInitiativeLabel(), chosen: chosen.len == 0)
  for row in vm.initiatives.rows:
    result.add InitiativeChoice(id: row.id, title: row.title, chosen: row.id == chosen)

proc launchForTitle*(vm: ControlCenterVM): string =
  ## Tracked: the title of the initiative the next launch is for; "" none.
  let id = vm.launchFor.val
  if id.len == 0: "" else: vm.initiatives.initiative(id).title

proc launchNotice*(vm: ControlCenterVM): tuple[line: string, failed, pending: bool] =
  ## Tracked: `Launching…` while a launch waits for Agent Harbor; then its
  ## answer (`Started on hub-a · …`, `Could not launch: …`, or `Not
  ## confirmed: …` when the answer was lost), kept until the next launch;
  ## empty before the first.
  let d = vm.composer.draft
  if d.phase == cpSending and d.sentIntent != riInstruct:
    return launchLine(ComposerRecord(text: d.sentText, intent: d.sentIntent,
                                     deliveries: d.deliveries))
  let last = vm.lastNotice.val
  (last.line, last.failed, false)

proc launching*(vm: ControlCenterVM): bool =
  ## Tracked: a launch (a task or a new initiative) was sent and Agent
  ## Harbor has not answered it yet. The form is locked meanwhile, and
  ## `launchNotice` says `Launching…`.
  let d = vm.composer.draft
  d.phase == cpSending and d.sentIntent != riInstruct

proc canRetry*(vm: ControlCenterVM): bool =
  ## Tracked: the last launch is not confirmed (its answer was lost), and the
  ## form still holds that launch, unchanged: `retry` sends it again, under
  ## its request id.
  vm.lastNotice.val.lost and not vm.launching and
    vm.composer.tracker.isUnconfirmed(vm.composer.formAction(tkManager))

proc recent*(vm: ControlCenterVM): seq[RecentLaunch] =
  ## Tracked: the recent launches, newest first.
  recentLaunches(vm.composer.draft.recent)

# ---------------------------------------------------------------------------
# Acting
# ---------------------------------------------------------------------------

proc retry*(vm: ControlCenterVM): bool =
  ## `Retry` under a launch that is not confirmed: the same launch, sent
  ## again under the same request id, so Agent Harbor answers for the task
  ## it may already have made. False, and nothing is sent, unless
  ## `canRetry`.
  if not untrack(proc(): bool = vm.canRetry): return false
  let before = vm.composer.tracker.sentCount
  vm.composer.submit()
  vm.composer.tracker.sentCount > before

proc newTask*(vm: ControlCenterVM) =
  ## `New task`: the launch form.
  vm.composer.chooseIntent(riLaunchTask)

proc newInitiative*(vm: ControlCenterVM) =
  ## `New initiative`: the initiative form.
  vm.composer.chooseIntent(riNewInitiative)

proc chooseInitiative*(vm: ControlCenterVM; id: string) =
  ## The initiative the next launch is for ("" for none): its manager
  ## becomes the launch's destination. An id the panel does not hold is
  ## refused rather than launching through no manager under its name, and
  ## so is any choice while a launch waits for its answer (the form is
  ## locked: the launch in flight keeps the manager it went to).
  if id == vm.launchFor.val or vm.launching: return
  var title, manager = ""
  if id.len > 0:
    let initiative = vm.initiatives.initiative(id)
    if initiative.id.len == 0: return
    title = initiative.title
    manager = initiative.manager
  vm.launchFor.val = id
  vm.composer.setTargets(launchTargets(title, manager))

proc openSession*(vm: ControlCenterVM; id: string) =
  ## Asks the host to show a session's tab: a waiting one, or the one an
  ## accepted launch made.
  if id.len == 0: return
  vm.requestedSession.val = id
  vm.requests.val = vm.requests.val + 1

proc moveFocus*(vm: ControlCenterVM; delta: int): bool =
  ## `Down` / `Up` over the waiting sessions: the next or previous row,
  ## wrapping; the first (or last) when none is focused, or the focused one
  ## stopped waiting. False when nothing waits.
  var ids: seq[string]
  for row in vm.waiting: ids.add row.item.id
  if ids.len == 0 or delta == 0: return false
  let at = ids.find(vm.focused.val)
  let next =
    if at < 0: (if delta > 0: 0 else: ids.high)
    else: ((at + delta) mod ids.len + ids.len) mod ids.len
  vm.focused.val = ids[next]
  true

proc openFocused*(vm: ControlCenterVM): bool =
  ## `Enter`: opens the focused waiting session (the first when none is
  ## focused). False when nothing waits.
  if vm.focused.val.len == 0 and not vm.moveFocus(1): return false
  var still = false
  for row in vm.waiting:
    if row.item.id == vm.focused.val: still = true
  if not still and not vm.moveFocus(1): return false
  vm.openSession(vm.focused.val)
  true
