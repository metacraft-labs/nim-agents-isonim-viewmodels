## `InboxItemVM`: one inbox item's page -- an ITEM PAGE pattern: what the
## agent asks or reports, and the form that answers it, on a page of its own
## (never a modal, and never replaced while the operator is on it).
##
## The domain is nim-agents' `inbox` (`InboxItemDetail`, `validateAnswer`)
## and `operator_actions` (the typed writes). This viewmodel publishes the
## item's page and holds the answer form:
##
## - **what the data puts in**: the load state, the item's page
##   (`detail`), the reason it cannot be loaded;
## - **what the reader sets**: the typed text, the chosen options, a
##   confirmation's decision, a sudo password (kept only until the action
##   that carries it is sent, and dropped when the page is hidden, the
##   source resets or the viewmodel is disposed), whether the page is
##   visible.
##
## **Answering.** `submit` builds the action the item's kind needs (an
## answer, the next instruction after an ended turn, a feedback response),
## checks it with `validateAnswer` and, only when it is valid, hands it to
## the shared `ActionTracker`, which sends it through the data source's
## `submitAction`. `choosePermission`, `decideApproval`, `cancelLogin`,
## `sendDraft` and `setPriority` are the page's buttons. The page's answer
## state (`phase`) is the tracker's state of its last action: submitting,
## answered (`Answer sent; waiting for the agent to continue.`), failed
## (`Failed to submit answer`, with the reason).
##
## **A login request** is drawn in one of its states (`loginState`,
## `loginText`): pending (the local-desktop handoff), cancelling (the
## server says so, or the operator's Cancel is in flight), completed in place
## (`Signed in to <provider> — login complete`), failed; a carry error (the
## sign-in finished but the agent could not take it up, and the request stays
## pending) is shown inline (`loginError`). When the item holds no request,
## or the operator's Cancel was confirmed (the request is withdrawn), the
## page says `No pending login requests.` (`hasLoginRequest` false). Cancel
## is offered only on a pending request with no cancel in flight
## (`canCancelLogin`); Continue only on a completed one (`canContinueLogin`),
## where it moves on from the item: the host binds it (the Inbox panel to
## its Next), since the page holds no order of its own.
##
## **Expiry.** A feedback request past its `expiresAt` is drawn with the
## `Expired` badge (`expiredBadge`, the request's state), and a submission
## to it is refused with the domain's message (`This request has expired`,
## `validation`): the badge says what the request is, the message why the
## press did nothing.
##
## **The viewing heartbeat.** While the page is visible (`setVisible`), the
## viewmodel tells the server the operator is looking at the session's
## waiting item: `markViewing` once when it becomes visible, then every
## `ViewingHeartbeatMs` on its clock, through the source's `submitAction`;
## it stops when the page is hidden or the viewmodel disposed.
##
## **The clock.** The page keeps time on nim-everywhere's time facade
## (`nim_everywhere/time`), the clock IsoNim's readiness marks and services
## run on: the heartbeat is a `scheduleEvery` timer, and a test drives it, the
## readiness marks and `submit`'s expiry with one installed
## `FakeAsyncContext`. `submit` judges expiry at the wall-clock moment
## (Unix milliseconds, the unit of a request's deadline): the installed
## fake context's `nowMs`, otherwise the host's clock.
##
## **Secrets.** A sudo password is held on the viewmodel only until the
## action that carries it is sent (the approval reads it into that action
## first). It is also dropped when the page is hidden, the source resets
## or the viewmodel is disposed, so a receipt that never arrives cannot
## leave it behind. It is never published through a signal (`passwordSet`
## says only whether one is typed).
##
## **Loading.** The page's load is an async value (`source_loads.nim`,
## `createSourceLookup`): `state`, `error` and `unresolvable` are derived
## from it, a load while one is out replaces it, and an answer that comes
## after the page was disposed moves nothing. The source's answer that it
## does not hold the item (`missing`) is an answer, not a failure, so the
## page can say the item is unresolvable rather than that loading failed.
## `readiness` records when the page is shown (element `inbox-item`), per
## load; an item the source does not hold marks nothing.

import std/[strutils, times]
import isonim/core/[signals, computation, owner, clock, batch]
import isonim/viewmodel
import nim_everywhere/time
import nim_agents/agent_harbor/operator_actions
import ./data_source
import ./source_loads
import ./action_tracker

# `clock` stays exported: the page no longer uses IsoNim's clock, but
# modules that import this one for `ClockBase` keep compiling.
export data_source, action_tracker, viewmodel, signals, computation, clock

const
  ItemLoadingNotice* = "Loading the item\xE2\x80\xA6"
  ItemErrorTitle* = "Could not load this item"
  AnswerSentText* = "Answer sent; waiting for the agent to continue."
  AnswerFailedText* = "Failed to submit answer"
  SubmittingText* = "Submitting\xE2\x80\xA6"
  ApprovalConfirmingText* = "Confirm it is you in the system's dialog\xE2\x80\xA6"
    ## An approval request's verdict waiting on the operating system's
    ## confirmation of the person (polkit's dialog or password prompt).
  ApprovalApprovedText* = "Approved."
  ApprovalRejectedText* = "Rejected."
  ApprovalNotDecidedText* = "Not decided"
    ## Followed by Agent Harbor's reason (not confirmed, no decision key, a
    ## revoked front-end, ...); the request stays pending.
  ExpiredBadge* = "Expired"
  LocalSignInText* = "A sign-in window has opened on this desktop."
  CancellingSignInText* = "Cancelling sign-in\xE2\x80\xA6"
  SignInFailedText* = "Sign-in failed"
  NoLoginRequestText* = "No pending login requests."
  CancelFailedText* = "Failed to cancel the sign-in"

type
  PagePhase* = enum
    ppIdle = "idle"
    ppSubmitting = "submitting"
    ppAnswered = "answered"
    ppFailed = "failed"

  InboxItemVM* = ref object of ViewModel
    source: AgentHarborDataSource
    tracker: ActionTracker
    item*: InboxItemRef
    sessionId*: string
    loaded: Signal[bool]
      ## True from the first `load`: the item's page is asked.
    page: AsyncValue[DataResult[InboxItemDetail]]
      ## The item's page as the source answered it: found, or `missing`.
    readiness*: ReadinessMarks
      ## Per load: `inbox-item` is shown.
    detail: InboxItemDetail
    password: string
    resets: Subscription[StreamReset]
      ## The source's resets, opened on `load`: one drops a password still
      ## held. Cancelled when the page is disposed.
    lastTarget: string
    visible: bool
    timer: TimerHandle
      ## The heartbeat's periodic timer while the page is visible (nil
      ## otherwise).
    heartbeats: int
    revision*: Signal[int]
      ## Moves whenever the data changes the page.
    state*: Memo[AsyncState]
      ## `asIdle` before `load`, `asLoading` while it is out (a reload too),
      ## `asReady`, `asError` with `error` (the load failed) or
      ## `unresolvable` (the source does not hold the item).
    error*: Memo[string]
    unresolvable*: Memo[string]
    text*: Signal[string]
    choices*: Signal[seq[string]]
    decision*: Signal[string]
    passwordSet*: Signal[bool]
    validation*: Signal[string]
      ## Why the last press sent nothing ("" when it sent).
    focusInput*: Signal[int]
      ## Moves when a host should put the focus in the page's input.

proc stopHeartbeat(vm: InboxItemVM)
proc forgetPassword(vm: InboxItemVM)
proc followResets(vm: InboxItemVM)

proc newInboxItemVM*(source: AgentHarborDataSource; item: InboxItemRef;
                     sessionId: string; tracker: ActionTracker = nil): InboxItemVM =
  ## The page of `item` (of the session `sessionId`) over `source`; nothing
  ## loads until `load`. `tracker` is shared with the other viewmodels that
  ## send actions (a new one when nil). The page keeps time on
  ## nim-everywhere's clock (see the module's header).
  withViewModel proc(dispose: proc()): InboxItemVM =
    let vm = InboxItemVM(source: source, item: item, sessionId: sessionId,
                         tracker: (if tracker.isNil: newActionTracker() else: tracker),
                         revision: createSignal(0), loaded: createSignal(false),
                         readiness: newReadinessMarks("agent-harbor:"),
                         text: createSignal(""), choices: createSignal(newSeq[string]()),
                         decision: createSignal(""), passwordSet: createSignal(false),
                         validation: createSignal(""), focusInput: createSignal(0))
    # Disposing the page drops a sudo password it still holds, leaves the
    # source's resets and stops its heartbeat.
    onCleanup proc() =
      vm.forgetPassword()
      vm.resets.cancel()
      vm.stopHeartbeat()
    let target = vm
    vm.page = createSourceLookup[InboxItemRef, InboxItemDetail](
      proc(): Option[InboxItemRef] =
        if target.loaded.val: some(target.item) else: none(InboxItemRef),
      proc(item: InboxItemRef; done: ItemDetailCallback) =
        target.source.loadInboxItemDetail(item, done),
      proc(item: InboxItemRef; detail: InboxItemDetail) =
        target.detail = detail
        if target.sessionId.len == 0: target.sessionId = detail.sessionId
        target.revision.val = target.revision.val + 1,
      vm.readiness, "inbox-item")
    let page = vm.page
    vm.state = createMemo(proc(): AsyncState = lookupStateOf(page))
    vm.error = createMemo(proc(): string = page.error)
    vm.unresolvable = createMemo(proc(): string = missingReasonOf(page))
    vm

proc tracker*(vm: InboxItemVM): ActionTracker = vm.tracker

proc bump(vm: InboxItemVM) =
  vm.revision.val = vm.revision.val + 1

proc load*(vm: InboxItemVM) =
  ## Loads the item's page; `asLoading` until the source answers. A load
  ## while one is out replaces it. Starts the readiness marks again, and
  ## follows the source's resets (a reload replaces that subscription).
  vm.followResets()
  vm.readiness.beginLoad()
  if untrack(proc(): bool = vm.loaded.val):
    vm.page.refresh(pending = true)
  else:
    vm.loaded.val = true

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

proc detail*(vm: InboxItemVM): InboxItemDetail =
  ## Tracked: the item's page as loaded.
  discard vm.revision.val
  vm.detail

proc kind*(vm: InboxItemVM): InboxKind =
  discard vm.revision.val
  vm.detail.kind

proc notice*(vm: InboxItemVM): string =
  ## Tracked: what the page centres instead of its content ("" when it shows
  ## the content or an error block under `ItemErrorTitle`).
  case vm.state.val
  of asLoading: ItemLoadingNotice
  of asError: (if vm.unresolvable.val.len > 0: vm.unresolvable.val else: "")
  else: ""

proc banner*(vm: InboxItemVM): string =
  ## Tracked: a question's banner (blocked or not); "" for other kinds.
  discard vm.revision.val
  if vm.detail.kind in {ikBlockedQuestion, ikUnknown}: vm.detail.bannerText else: ""

proc leadsWithSummary*(vm: InboxItemVM): bool =
  ## Tracked: the operator no longer remembers the session, so its executive
  ## summary comes first; a familiar session shows the agent's messages only.
  discard vm.revision.val
  not vm.detail.familiar and vm.detail.executiveSummary.len > 0

proc optionsNotice*(vm: InboxItemVM): string =
  ## Tracked: `No options were provided for this question.` for a choice
  ## question that has none.
  discard vm.revision.val
  if vm.detail.kind == ikBlockedQuestion and vm.detail.form in {qfSingle, qfMulti} and
      vm.detail.options.len == 0: NoOptionsText
  else: ""

proc approvalLines*(vm: InboxItemVM): seq[string] =
  ## Tracked: each queued sudo or network approval as one line
  ## (`<command> in order to: <reason>`).
  discard vm.revision.val
  for a in vm.detail.approvals: result.add a.approvalSummary

proc approvalSubject*(request: ApprovalRequest): string =
  ## What a queued approval asks for, drawn as code on a line of its own:
  ## the command of a sudo approval, the domain of a network one, an
  ## agent's approval request's summary.
  case request.scope
  of asNetwork: request.domain
  of asRequest: request.summary
  of asSudo: request.command

proc approvalPurpose*(request: ApprovalRequest): string =
  ## Why the agent asks, as the agent gave it ("" for no reason given),
  ## drawn as prose under the subject; for an agent's approval request, its
  ## category and status (`publication.approve, pending`).
  if request.scope == asRequest:
    if request.status.len > 0: request.category & ", " & request.status
    else: request.category
  else: request.reason

proc approvalHandoff*(vm: InboxItemVM; requestId: string): string =
  ## Tracked: where the approval `requestId` is decided when it is not
  ## decided here (an agent's approval request, which needs Agent Harbor's
  ## person credential: `decidedInAgentHarbor`), the session's page in Agent
  ## Harbor's own UI; "" for an approval decided on this page. A view shows
  ## an `Open in Agent Harbor` control in place of Approve and Deny for it.
  discard vm.revision.val
  for a in vm.detail.approvals:
    if a.requestId == requestId and a.decidedInAgentHarbor:
      return approvalHandoffUrl(vm.sessionId)
  ""

proc itemTarget(vm: InboxItemVM): string =
  ## The tracker's target of an action answering this item (`targetOf`).
  "item:" & vm.item.server & ":" & vm.item.id

proc pageTarget(vm: InboxItemVM): string =
  ## The target whose state the page shows: its last action's, or, before
  ## the page sent one, an answer to its item sent from another page of it.
  if vm.lastTarget.len > 0: vm.lastTarget else: vm.itemTarget

proc cancelEntry(vm: InboxItemVM): tuple[found: bool, entry: TrackedAction] =
  ## The last action on this item when it is a cancel of its login request
  ## (from this page or another page of the same item).
  let e = vm.tracker.entryOf(vm.itemTarget)
  (e.status != astIdle and e.action.kind == oaCancelLogin, e)

proc hasLoginRequest*(vm: InboxItemVM): bool =
  ## Tracked: the page has a login request to show: the item is a login
  ## request, it names one, and the operator's Cancel of it was not
  ## confirmed (a withdrawn request is gone).
  discard vm.revision.val
  if vm.detail.kind != ikLoginRequest or vm.detail.login.requestId.len == 0:
    return false
  let c = vm.cancelEntry
  not (c.found and c.entry.status == astConfirmed)

proc loginState*(vm: InboxItemVM): LoginState =
  ## Tracked: the login request's state as the page draws it: the server's,
  ## except `lsCancelling` while the operator's Cancel of a pending request
  ## is in flight.
  discard vm.revision.val
  let c = vm.cancelEntry
  if vm.detail.login.state == lsPending and c.found and c.entry.status == astSubmitting:
    lsCancelling
  else: vm.detail.login.state

proc loginText*(vm: InboxItemVM): string =
  ## Tracked: the login request's state line: the local-desktop handoff (a
  ## remote view's prompt), `Cancelling sign-in…`, `Signed in to <provider> —
  ## login complete`, `Sign-in failed`; `No pending login requests.` for a
  ## login item with no request; "" for another kind.
  discard vm.revision.val
  if vm.detail.kind != ikLoginRequest: return ""
  if not vm.hasLoginRequest: return NoLoginRequestText
  let login = vm.detail.login
  case vm.loginState
  of lsPending: (if login.mode == lmLocalDesktop: LocalSignInText else: login.prompt)
  of lsCancelling: CancellingSignInText
  of lsCompleted: "Signed in to " & login.provider & " \xE2\x80\x94 login complete"
  of lsFailed: SignInFailedText

proc loginError*(vm: InboxItemVM): string =
  ## Tracked: the error shown inline under the request: a pending request's
  ## carry error, or why a sign-in failed; "" otherwise.
  if not vm.hasLoginRequest: return ""
  case vm.loginState
  of lsPending, lsFailed: vm.detail.login.error
  of lsCancelling, lsCompleted: ""

proc canCancelLogin*(vm: InboxItemVM): bool =
  ## Tracked: Cancel is offered: a pending request (a carry error keeps it
  ## pending) whose cancel is not in flight.
  vm.state.val == asReady and vm.hasLoginRequest and vm.loginState == lsPending

proc canContinueLogin*(vm: InboxItemVM): bool =
  ## Tracked: Continue is offered: the login request completed (the sign-in
  ## is confirmed in place), so the operator can move on from it. It sends
  ## nothing; what moving on means is the host's (`Next` in the Inbox panel).
  vm.state.val == asReady and vm.hasLoginRequest and vm.loginState == lsCompleted

proc isExpired*(vm: InboxItemVM; nowMs: int64): bool =
  ## Tracked: a feedback request past its deadline.
  discard vm.revision.val
  vm.detail.kind == ikAsyncFeedback and vm.detail.feedback.isExpired(nowMs)

proc expiredBadge*(vm: InboxItemVM; nowMs: int64): string =
  ## Tracked: `Expired` for a feedback request past its deadline, "" otherwise.
  if vm.isExpired(nowMs): ExpiredBadge else: ""

proc phase*(vm: InboxItemVM): PagePhase =
  ## Tracked: the state of the page's last action (or of the last answer to
  ## its item, when this page has sent none).
  discard vm.revision.val
  case vm.tracker.statusOf(vm.pageTarget)
  of astIdle: ppIdle
  of astSubmitting: ppSubmitting
  of astConfirmed: ppAnswered
  of astFailed: ppFailed

proc phaseText*(vm: InboxItemVM): string =
  ## Tracked: the line under the form for the page's last action. A login
  ## request's Cancel has none while it is in flight or once it is confirmed
  ## (the request's own line says `Cancelling sign-in…`, then `No pending
  ## login requests.`), and `Failed to cancel the sign-in` when refused.
  let entry = vm.tracker.entryOf(vm.pageTarget)
  let cancel = entry.status != astIdle and entry.action.kind == oaCancelLogin
  if entry.status != astIdle and entry.action.kind == oaDecideApproval and
      entry.action.scope == asRequest:
    # An approval request's verdict waits on the person: the operating
    # system's confirmation (a polkit dialog, a password prompt) is up while
    # it is in flight.
    return case vm.phase
      of ppIdle: ""
      of ppSubmitting: ApprovalConfirmingText
      of ppAnswered:
        (if entry.action.decision == $adApprove: ApprovalApprovedText
         else: ApprovalRejectedText)
      of ppFailed:
        (if entry.reason.len > 0: ApprovalNotDecidedText & ": " & entry.reason
         else: ApprovalNotDecidedText)
  case vm.phase
  of ppIdle: ""
  of ppSubmitting: (if cancel: "" else: SubmittingText)
  of ppAnswered: (if cancel: "" else: AnswerSentText)
  of ppFailed:
    let head = if cancel: CancelFailedText else: AnswerFailedText
    if entry.reason.len > 0: head & ": " & entry.reason else: head

proc heartbeats*(vm: InboxItemVM): int =
  ## How many viewing heartbeats the page has sent.
  vm.heartbeats

proc isVisible*(vm: InboxItemVM): bool = vm.visible

# ---------------------------------------------------------------------------
# The form
# ---------------------------------------------------------------------------

proc setText*(vm: InboxItemVM; text: string) =
  vm.text.val = text
  vm.validation.val = ""

proc toggleChoice*(vm: InboxItemVM; optionId: string) =
  ## A multi-choice option on or off; a single choice replaces the choice.
  var chosen = vm.choices.val
  if vm.detail.form == qfSingle and vm.detail.kind != ikAsyncFeedback:
    chosen = if optionId in chosen: @[] else: @[optionId]
  else:
    let at = chosen.find(optionId)
    if at >= 0: chosen.delete(at) else: chosen.add optionId
  vm.choices.val = chosen
  vm.validation.val = ""

proc setDecision*(vm: InboxItemVM; decision: string) =
  ## A confirmation's `approve` or `reject`.
  vm.decision.val = decision
  vm.validation.val = ""

proc setPassword*(vm: InboxItemVM; password: string) =
  ## The sudo password typed into an approval. Held until the action that
  ## carries it is sent, and dropped on hide, reset and dispose.
  vm.password = password
  vm.passwordSet.val = password.len > 0

proc forgetPassword(vm: InboxItemVM) =
  ## Drops the typed sudo password. `passwordSet` is the only thing a view
  ## can see of it, and it says the field is empty.
  vm.password = ""
  vm.passwordSet.val = false

proc followResets(vm: InboxItemVM) =
  ## Follows the source's resets for as long as the page is loaded. A reset
  ## drops a password still held; an error answer (a source with no resets)
  ## changes nothing. Replaces the previous subscription.
  vm.resets.cancel()
  if vm.source.isNil: return
  let target = vm
  vm.resets = vm.source.subscribeResets(
    proc(answer: DataResult[StreamReset]): ProgressDelivery =
      if answer.ok: target.forgetPassword()
      pdUnchanged)

proc wallNowMs(): int64 =
  ## The wall-clock moment in Unix milliseconds on nim-everywhere's clock:
  ## the installed fake context's reading (tests set it to the moment they
  ## mean), otherwise the host's clock. Not `monotonicNowMs`: a request's
  ## deadline is a server timestamp, and a monotonic reading is not
  ## comparable with it. The facade has no wall-clock reading of its own.
  let fake = currentFakeContext()
  if not fake.isNil: fake.nowMs else: int64(epochTime() * 1000)

proc send(vm: InboxItemVM; action: OperatorAction): bool =
  ## Hands `action` to the tracker. The password is forgotten as soon as
  ## the tracker takes the action, not when the source answers: the
  ## approval path has already copied it into `action`, and a receipt that
  ## never arrives must not leave it on the page. A press the tracker
  ## refuses sends nothing and keeps the password for the retry.
  vm.validation.val = ""
  vm.lastTarget = action.targetOf
  let target = vm
  result = vm.tracker.submit(vm.source, action, proc(entry: TrackedAction) =
    target.bump())
  if result: vm.forgetPassword()
  vm.bump()

proc submit*(vm: InboxItemVM; nowMs = -1'i64): bool =
  ## Sends the form's answer: an answer to a question, the next instruction
  ## after an ended turn, a response to a feedback request. False, and
  ## nothing is sent, when the form is not valid (`validation` says why),
  ## when the page has not loaded, or while the item's last action is still
  ## submitting. `nowMs` is the moment expiry is judged at, in Unix
  ## milliseconds; when -1, the wall-clock moment on the page's clock (the
  ## installed fake context's, otherwise the host's).
  if vm.state.val != asReady: return false
  let now = if nowMs >= 0: nowMs else: wallNowMs()
  let d = vm.detail
  let answer = Answer(text: vm.text.val, choices: vm.choices.val,
                      decision: vm.decision.val)
  let problem = validateAnswer(d, answer, now)
  if problem.len > 0:
    vm.validation.val = problem
    return false
  let action =
    case d.kind
    of ikEndedTurn:
      sendInstruction(vm.sessionId, answer.text, itemId = vm.item.id,
                      server = vm.item.server)
    of ikAsyncFeedback:
      respondFeedback(d.feedback.taskId, d.feedback.id, answer.text, answer.choices,
                      answer.decision, sessionId = vm.sessionId, itemId = vm.item.id,
                      server = vm.item.server)
    else:
      answerQuestion(vm.sessionId, d.requestId, answer.text, answer.choices,
                     answer.decision, itemId = vm.item.id, server = vm.item.server)
  vm.send(action)

proc choosePermission*(vm: InboxItemVM; optionId: string): bool =
  ## One of the agent's permission options (`allow_once`, …).
  if vm.state.val != asReady: return false
  var known = false
  for o in vm.detail.permissionOptions:
    if o.id == optionId: known = true
  if not known:
    vm.validation.val = "Unknown option: " & optionId
    return false
  vm.send(decidePermission(vm.sessionId, vm.detail.requestId, optionId,
                           itemId = vm.item.id, server = vm.item.server))

proc decideApproval*(vm: InboxItemVM; requestId: string;
                     decision: ApprovalDecision): bool =
  ## Approves (for once or for the session) or denies one queued sudo or
  ## network approval; a sudo approval carries the typed password. An
  ## agent's approval request is never decided here (`approvalHandoff`):
  ## false, nothing is sent, and the validation says where it is decided.
  if vm.state.val != asReady: return false
  for a in vm.detail.approvals:
    if a.requestId == requestId and a.decidedInAgentHarbor:
      vm.validation.val = "Decide this approval request in Agent Harbor"
      return false
    if a.requestId == requestId:
      let password = if a.scope == asSudo and decision != adDeny: vm.password else: ""
      return vm.send(operator_actions.decideApproval(vm.sessionId, requestId, decision,
                                                     a.scope, password,
                                                     itemId = vm.item.id,
                                                     server = vm.item.server))
  vm.validation.val = "Unknown approval: " & requestId
  false

proc canDecideApprovalRequest*(vm: InboxItemVM; requestId: string): bool =
  ## Whether the card offers Approve and Reject for the agent's approval
  ## request `requestId`: the source decides approval requests through its
  ## host's decider (`decidesApprovalRequests`; agent-harbor APR-AREQ12).
  ## False for a sudo or network approval, which has its own buttons, and
  ## for a request this page does not hold.
  if vm.state.val != asReady or not vm.source.decidesApprovalRequests:
    return false
  for a in vm.detail.approvals:
    if a.requestId == requestId: return a.decidedInAgentHarbor
  false

proc decideApprovalRequest*(vm: InboxItemVM; requestId: string; approve: bool;
                            reason = ""): bool =
  ## Approves the agent's approval request `requestId`, or rejects it with
  ## `reason`, through the source's decider: the host has Agent Harbor
  ## confirm the person and sign the decision. False, and nothing is sent,
  ## when the source has no decider (the request is then decided in Agent
  ## Harbor, `approvalHandoff`), for a rejection without a reason, and for a
  ## request this page does not hold; `validation` says which.
  if vm.state.val != asReady: return false
  var found = false
  for a in vm.detail.approvals:
    if a.requestId == requestId and a.decidedInAgentHarbor:
      found = true
  if not found:
    vm.validation.val = "Unknown approval request: " & requestId
    return false
  if not vm.source.decidesApprovalRequests:
    vm.validation.val = "Decide this approval request in Agent Harbor"
    return false
  if not approve and reason.strip.len == 0:
    vm.validation.val = "A rejection needs a reason"
    return false
  vm.send(operator_actions.decideApprovalRequest(vm.sessionId, requestId, approve,
                                                 reason.strip, itemId = vm.item.id,
                                                 server = vm.item.server))

proc cancelLogin*(vm: InboxItemVM): bool =
  ## Withdraws the login request. False, and nothing is sent, unless Cancel
  ## is offered (`canCancelLogin`).
  if not vm.canCancelLogin: return false
  vm.send(operator_actions.cancelLogin(vm.sessionId, vm.detail.login.requestId,
                                       itemId = vm.item.id, server = vm.item.server))

proc sendDraft*(vm: InboxItemVM): bool =
  ## Sends the draft a manager prepared, as it is: to a feedback request as
  ## its response (the request is the feedback's, not the session's), to a
  ## question as its answer.
  if vm.state.val != asReady or not vm.detail.draft.present: return false
  let d = vm.detail
  if d.kind == ikAsyncFeedback:
    return vm.send(respondFeedback(d.feedback.taskId, d.feedback.id, d.draft.text,
                                   d.draft.choices, sessionId = vm.sessionId,
                                   itemId = vm.item.id, server = vm.item.server))
  vm.send(operator_actions.sendDraft(vm.sessionId, d.requestId, d.draft.text,
                                     d.draft.choices, itemId = vm.item.id,
                                     server = vm.item.server))

proc setPriority*(vm: InboxItemVM; priority: InboxPriority): bool =
  ## The session's priority (keys `1`-`4`, or the menu).
  vm.send(operator_actions.setPriority(vm.sessionId, $priority, server = vm.item.server))

# ---------------------------------------------------------------------------
# The viewing heartbeat
# ---------------------------------------------------------------------------

proc beat(vm: InboxItemVM) =
  inc vm.heartbeats
  vm.source.submitAction(markViewing(vm.sessionId, vm.item.server),
                         proc(answer: DataResult[ActionReceipt]) = discard)

proc scheduleBeats(vm: InboxItemVM) =
  ## Every `ViewingHeartbeatMs` until `stopHeartbeat` cancels it. A periodic
  ## timer, not a chain of one-shot timers: under fake time a one-shot timer
  ## armed from a firing counts from the end of the `advance`, not from the
  ## firing, so a chain would fall behind; `scheduleEvery` keeps the cadence.
  let target = vm
  vm.timer = scheduleEvery(ViewingHeartbeatMs, proc() =
    if target.visible: target.beat())

proc stopHeartbeat(vm: InboxItemVM) =
  vm.visible = false
  if not vm.timer.isNil:
    cancelTimer(vm.timer)
    vm.timer = nil

proc setVisible*(vm: InboxItemVM; visible: bool) =
  ## The host shows or hides the page: visible starts the heartbeat (one at
  ## once, then one every `ViewingHeartbeatMs`), hidden stops it. Hiding
  ## also drops a sudo password the page is still holding, including a host
  ## that sets the page hidden when it already is.
  if not visible: vm.forgetPassword()
  if visible == vm.visible: return
  if visible:
    vm.visible = true
    vm.beat()
    vm.scheduleBeats()
  else:
    vm.stopHeartbeat()
