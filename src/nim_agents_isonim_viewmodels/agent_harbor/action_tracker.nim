## `ActionTracker`: the operator's submitted actions and what became of each
## -- idle, submitting, confirmed, failed or not confirmed with the reason --
## shared by the viewmodels that send actions (the Changes panel, the inbox,
## an inbox item's page, the composers), so a press made on one surface
## shows the same state on every surface that names the same target.
##
## An action's state moves only on the source's answer to
## `AgentHarborDataSource.submitAction`: `submitting` until it answers,
## `confirmed` when it answered with a receipt, `failed` with the source's
## reason when it refused the action or could not send it, and
## `not confirmed` with the reason when the action was sent and its answer
## was lost (the connection failed, or no answer came within the write's
## timeout) or was a 5xx: Agent Harbor may have applied it, so a source's
## restart (`clearSettled`) keeps it. A source that never answers leaves
## the action `submitting`. Nothing here decides that an action worked.
##
## **A request id per action.** The tracker makes each action's request id
## once (`newRequestId`, a random UUID) and hands it to the source with the
## action, which sends it as the `Idempotency-Key` of the write. Sending
## the same action again keeps its id: `retry` re-sends an action that
## failed or was not confirmed under the id it was first sent under, and
## the same action submitted again while it is not confirmed (a press on
## the unchanged form) is the same write, under the same id. So Agent
## Harbor, which may already have applied it, answers for the write it
## applied rather than applying it twice. Any other action, or the same
## one after it was confirmed or refused, is a new write under a new id.
##
## **One action in flight per target** (`targetOf`: an inbox item, a spec
## card, a session's priority, its viewing heartbeat): a second press on a
## target whose action is still submitting is refused and sends nothing.
##
## **Secrets.** The tracker keeps each action with its secrets forgotten
## (`clearSecrets`): a sudo password reaches the source once, inside the
## submitted action, and is never held here. So the Retry of an action that
## carried one (`secretForgotten`) needs it again: the surface asks the
## operator and re-sends the whole action (`retry` with the action).
##
## **Reacting to settled actions.** Each move of an action's state (sent,
## then confirmed, failed or not confirmed) is recorded as a
## `SettledAction`, and `settled` holds the newest. A surface that acts on
## the moves themselves, not only on the state they leave, reads them from
## an effect of its own (`followSettled`, or by hand: `settledCursor`, then
## `take` in the effect): the effect runs once each write or batch that
## moved an action has ended, and `take` returns every move since the last
## run, in order, so none made inside a batch is lost. The inbox does this
## to tell its own answers from changes it did not cause (auto-switch moves
## only for the operator's own action). The effect is the surface's, made
## under its owner and disposed with it; the tracker keeps no list of its
## readers. The deprecated `listen` is such an effect in a root of its own.
##
## The moves form a chain: each links to the one after it, and the tracker
## holds only the newest. A move stays reachable from every cursor that has
## not read past it and is freed once none has, so the chain never grows
## beyond what some live reader has not seen yet. So a cursor must not
## outlive its reader: `followSettled` makes the effect and a cursor that
## only that effect holds, freed when the effect is disposed even while the
## reader's own objects are still referenced (a disposed viewmodel a host
## keeps). A cursor kept anywhere else holds every move made after its
## last `take` for as long as it is kept.

import std/tables
import isonim/core/[signals, computation]
from isonim/core/batch import batch, untrack
from isonim/core/owner import createRoot, runWithOwner
import ./data_source

when defined(js):
  proc randomBytes(): seq[int] {.importjs: """(() => {
    const b = new Uint8Array(16);
    const c = globalThis.crypto;
    if (c && typeof c.getRandomValues === 'function') c.getRandomValues(b);
    else for (let i = 0; i < 16; i++) b[i] = Math.floor(Math.random() * 256);
    return Array.from(b);
  })()""".}
    ## 16 bytes from the platform's cryptographic source (`crypto`, in a
    ## browser, Electron and Node alike).
else:
  import std/sysrand
  from std/random import initRand, rand
  from std/times import getTime, toUnix, nanosecond

  var fallbackCount {.threadvar.}: int

  proc randomBytes(): seq[int] =
    ## 16 bytes from the platform's cryptographic source; should it fail
    ## (it does not, where this runs), from a generator seeded with the
    ## clock and a count, which still makes each id of this process new.
    var bytes: array[16, byte]
    if not urandom(bytes):
      inc fallbackCount
      let now = getTime()
      var r = initRand(now.toUnix * 1_000_000_000 + now.nanosecond + fallbackCount)
      for b in bytes.mitems: b = byte(r.rand(255))
    for b in bytes: result.add int(b)

proc newRequestId*(): string =
  ## A new request id: a random UUID (version 4), the form an
  ## `Idempotency-Key` takes. 36 characters, never empty.
  const hex = "0123456789abcdef"
  var bytes = randomBytes()
  bytes[6] = (bytes[6] and 0x0f) or 0x40   # version 4
  bytes[8] = (bytes[8] and 0x3f) or 0x80   # the RFC variant
  for i, b in bytes:
    if i in [4, 6, 8, 10]: result.add '-'
    result.add hex[b shr 4]
    result.add hex[b and 0x0f]

type
  ActionStatus* = enum
    astIdle = "idle"
    astSubmitting = "submitting"
    astConfirmed = "confirmed"
    astFailed = "failed"
      ## Refused, or never sent: Agent Harbor did not apply it.
    astNotConfirmed = "not confirmed"
      ## Sent, and its answer was lost: Agent Harbor may have applied it.
      ## Its Retry re-sends it under its request id.

  TrackedAction* = object
    target*: string
    action*: OperatorAction   ## as submitted, its secrets forgotten
    status*: ActionStatus
    reason*: string           ## astFailed / astNotConfirmed: the source's reason
    message*: string          ## astConfirmed: what the receipt said, if anything
    idempotencyKey*: string
      ## The request id it was sent under (`newRequestId`): one per action,
      ## kept when the same action is sent again (`retry`).
    secretForgotten*: bool
      ## It carried a secret, which the tracker did not keep: its Retry
      ## needs the secret again.

  ActionListener* = proc(entry: TrackedAction) {.closure.}

  SettledAction* = ref object
    ## One move of an action's state, as the tracker recorded it.
    entry*: TrackedAction
      ## The action's entry after the move (`astSubmitting` when it was
      ## sent, `astConfirmed` / `astFailed` / `astNotConfirmed` when the
      ## source answered).
    number*: int
      ## 1 for the tracker's first move, one more for each after; 0 for the
      ## link the chain starts from, which is no move.
    next: SettledAction
      ## The move after this one (nil for the newest).

  SettledCursor* = ref object
    ## Where one reader of a tracker's moves is: the last move it took.
    tracker: ActionTracker
    seen: SettledAction

  RequestIdMaker* = proc(): string {.closure.}
    ## Makes a new request id (`newRequestId`, unless a host gives its own).

  ActionTracker* = ref object
    entries: seq[TrackedAction]
    makeRequestId: RequestIdMaker
    listenRoots: Table[int, proc()]
      ## The deprecated `listen`'s roots, by id, as their disposals.
    nextListener: int
    sent: int
    newest: SettledAction
      ## The newest move (what `settled` holds), kept untracked for `settle`.
    revision*: Signal[int]
      ## Moves whenever an action's state moves.
    settled*: Signal[SettledAction]
      ## Tracked: the newest move of an action's state (the starting link,
      ## numbered 0, before any). Written once per move, in the same batch
      ## as `revision`; read the moves through a `SettledCursor`.

const NotConfirmedPrefix* = "Not confirmed: "
  ## The words of an action whose answer was lost, before its reason.

proc notConfirmedText*(reason: string): string =
  ## `Not confirmed: <reason>`, the state of an action sent whose answer was
  ## lost (`astNotConfirmed`).
  if reason.len > 0: NotConfirmedPrefix & reason else: "Not confirmed"

proc newActionTracker*(makeRequestId: RequestIdMaker = nil): ActionTracker =
  ## A tracker with no action. It makes no reactive root and loads nothing:
  ## it has nothing to end, and lives as long as a surface holds it. Each
  ## action's request id comes from `makeRequestId` (`newRequestId` when
  ## nil): an id never made before, never empty.
  let start = SettledAction()
  ActionTracker(revision: createSignal(0), newest: start,
                settled: createSignal(start),
                makeRequestId: (if makeRequestId.isNil: newRequestId
                                else: makeRequestId))

proc bump(tracker: ActionTracker) =
  ## Moves `revision`, reading it untracked (`update`): a submit made from
  ## inside an effect must not make that effect a reader of `revision`.
  tracker.revision.update(proc(prev: int): int = prev + 1)

proc indexOf(tracker: ActionTracker; target: string): int =
  for i, e in tracker.entries:
    if e.target == target: return i
  -1

proc entryOf*(tracker: ActionTracker; target: string): TrackedAction =
  ## Tracked: the last action on `target` (status `astIdle` when none).
  discard tracker.revision.val
  let at = tracker.indexOf(target)
  if at < 0: TrackedAction(target: target, status: astIdle)
  else: tracker.entries[at]

proc statusOf*(tracker: ActionTracker; target: string): ActionStatus =
  ## Tracked: the state of the last action on `target`.
  tracker.entryOf(target).status

proc inFlight*(tracker: ActionTracker; target: string): bool =
  tracker.statusOf(target) == astSubmitting

proc sentCount*(tracker: ActionTracker): int =
  ## How many actions this tracker handed to a source.
  tracker.sent

proc settledCursor*(tracker: ActionTracker): SettledCursor =
  ## A cursor at the tracker's newest move (untracked): its `take` returns
  ## the moves made after this call.
  ##
  ## The cursor holds every move made after its last `take` for as long as
  ## it is referred to: let only the reader's effect refer to it (as
  ## `followSettled` does), not an object that outlives the reader.
  SettledCursor(tracker: tracker, seen: tracker.newest)

proc take*(cursor: SettledCursor): seq[TrackedAction] =
  ## Tracked (reads `settled`): every move made since the cursor's last
  ## `take` (or since it was made), oldest first, each the action's entry
  ## as that move left it; then the cursor is at the newest move. Called
  ## from an effect, it runs that effect again after each write or batch
  ## that moved an action, with all of its moves.
  let newest = cursor.tracker.settled.val
  var at = cursor.seen
  while at != newest and not at.next.isNil:
    at = at.next
    result.add at.entry
  cursor.seen = newest

proc followSettled*(tracker: ActionTracker;
                    react: proc(moves: seq[TrackedAction]) {.closure.}) =
  ## Makes, under the current owner, an effect that calls `react`, untracked,
  ## with the moves of each write or batch that moved an action, in order,
  ## once that write or batch has ended; never with none, never on being
  ## made. The effect ends with its owner. Its cursor is made here and held
  ## by the effect alone, so it is freed when the effect is disposed, however
  ## long the caller's own objects stay referenced.
  let cursor = tracker.settledCursor()
  createEffect proc() =
    let moves = cursor.take()
    if moves.len > 0:
      untrack(proc() = react(moves))

proc listen*(tracker: ActionTracker; listener: ActionListener): int {.deprecated:
    "react to the tracker's moves with `followSettled` under your own owner".} =
  ## Calls `listener` with each move of an action's state, in the order they
  ## were made, once the write or batch that made them has ended (outside a
  ## batch, before the call that moved the action returns); never on
  ## registering. Returns the id `unlisten` takes.
  ##
  ## Deprecated: a surface reacts to the moves with `followSettled`, an
  ## effect that ends with the surface's owner. This is that effect, in a
  ## root with no owner: it lives until `unlisten`, whatever owner was
  ## current when it was registered.
  inc tracker.nextListener
  let id = tracker.nextListener
  let t = tracker
  runWithOwner(nil, proc() =
    createRoot proc(dispose: proc()) =
      t.listenRoots[id] = dispose
      t.followSettled(proc(moves: seq[TrackedAction]) =
        for entry in moves: listener(entry)))
  id

proc unlisten*(tracker: ActionTracker; id: int) {.deprecated:
    "react to the tracker's moves with `followSettled` under your own owner".} =
  ## Ends the listener `id`; nothing for an id that is not listening.
  var dispose: proc()
  if tracker.listenRoots.pop(id, dispose): dispose()

proc settle(tracker: ActionTracker; entry: TrackedAction) =
  ## Records a move of an action's state: its entry, and a new newest link
  ## of the chain; the readers of `revision` and `settled` run once the
  ## write (or the batch around it) has ended.
  let at = tracker.indexOf(entry.target)
  if at < 0: tracker.entries.add entry else: tracker.entries[at] = entry
  let move = SettledAction(entry: entry, number: tracker.newest.number + 1)
  tracker.newest.next = move
  tracker.newest = move
  let t = tracker
  batch proc() =
    t.bump()
    t.settled.val = move

proc send(tracker: ActionTracker; source: AgentHarborDataSource;
          action: OperatorAction; kept: TrackedAction;
          done: proc(entry: TrackedAction) {.closure.}) =
  ## Marks `kept` submitting and hands `action` to `source` under its
  ## request id; the source's answer settles it.
  let t = tracker
  var sending = kept
  sending.status = astSubmitting
  sending.reason = ""
  sending.message = ""
  tracker.settle(sending)
  inc tracker.sent
  source.submitAction(action, proc(answer: DataResult[ActionReceipt]) =
    var entry = sending
    if answer.ok:
      entry.status = astConfirmed
      entry.message = answer.value.message
    elif answer.unconfirmed:
      entry.status = astNotConfirmed
      entry.reason = answer.error
    else:
      entry.status = astFailed
      entry.reason = answer.error
    t.settle(entry)
    if not done.isNil: done(entry), kept.idempotencyKey)

proc submit*(tracker: ActionTracker; source: AgentHarborDataSource;
             action: OperatorAction;
             done: proc(entry: TrackedAction) {.closure.} = nil): bool =
  ## Hands `action` to `source` under a request id and tracks it. False,
  ## and nothing is sent, while an earlier action on the same target is
  ## still submitting. The id is a new one (`newRequestId`), unless the
  ## last action on the target is this same action (its secrets aside) and
  ## was not confirmed: then it is that write again, under its id. `done`
  ## is called once the source answers (never, for a source that does not).
  ## Untracked: the refusal's check reads the tracker's state, but a
  ## submit made from inside an effect does not make that effect re-run
  ## when an action moves.
  let target = action.targetOf
  let t = tracker
  if source.isNil or untrack(proc(): bool = t.inFlight(target)): return false
  var kept = TrackedAction(target: target, action: action)
  kept.action.clearSecrets()
  kept.secretForgotten = kept.action != action
  let at = tracker.indexOf(target)
  if at >= 0 and tracker.entries[at].status == astNotConfirmed and
      tracker.entries[at].action == kept.action:
    kept.idempotencyKey = tracker.entries[at].idempotencyKey
  else:
    kept.idempotencyKey = tracker.makeRequestId()
  tracker.send(source, action, kept, done)
  true

proc retryable(tracker: ActionTracker; target: string): int =
  ## The index of the last action on `target` when it failed or was not
  ## confirmed; -1 otherwise.
  let at = tracker.indexOf(target)
  if at >= 0 and tracker.entries[at].status in {astFailed, astNotConfirmed}: at
  else: -1

proc retry*(tracker: ActionTracker; source: AgentHarborDataSource;
            target: string;
            done: proc(entry: TrackedAction) {.closure.} = nil): bool =
  ## Re-sends the last action on `target`, as it was sent and under the
  ## request id it was sent under, when it failed or was not confirmed.
  ## False, and nothing is sent, for any other action, and for one that
  ## carried a secret (`secretForgotten`): re-send that one whole, with its
  ## secret (the overload taking the action). Untracked, like `submit`.
  if source.isNil: return false
  let at = tracker.retryable(target)
  if at < 0 or tracker.entries[at].secretForgotten: return false
  let kept = tracker.entries[at]
  tracker.send(source, kept.action, kept, done)
  true

proc retry*(tracker: ActionTracker; source: AgentHarborDataSource;
            action: OperatorAction;
            done: proc(entry: TrackedAction) {.closure.} = nil): bool =
  ## Re-sends `action` under the request id it was sent under: it must be
  ## the last action on its target, the same once its secrets are forgotten,
  ## and that action failed or was not confirmed. What re-sends an action
  ## whose secret the tracker did not keep, with the secret asked for again.
  ## False, and nothing is sent, otherwise. Untracked, like `submit`.
  if source.isNil: return false
  let at = tracker.retryable(action.targetOf)
  if at < 0: return false
  var cleared = action
  cleared.clearSecrets()
  if cleared != tracker.entries[at].action: return false
  var kept = tracker.entries[at]
  kept.secretForgotten = cleared != action
  tracker.send(source, action, kept, done)
  true

proc isUnconfirmed*(tracker: ActionTracker; action: OperatorAction): bool =
  ## Tracked: the last action on `action`'s target is `action` (its secrets
  ## aside) and was not confirmed -- what a surface offers Retry for while
  ## its form still holds that action.
  var cleared = action
  cleared.clearSecrets()
  let entry = tracker.entryOf(action.targetOf)
  entry.status == astNotConfirmed and entry.action == cleared

proc clearSettled*(tracker: ActionTracker) =
  ## Forgets every confirmed or failed action: what a source's restart
  ## voids. Keeps those still submitting, and those not confirmed with
  ## their request ids: Agent Harbor may have applied them, so after the
  ## restart their Retry still sends the same write under the same id.
  var kept: seq[TrackedAction]
  for e in tracker.entries:
    if e.status in {astSubmitting, astNotConfirmed}: kept.add e
  if kept.len != tracker.entries.len:
    tracker.entries = kept
    tracker.bump()

proc forget*(tracker: ActionTracker; target: string) =
  ## Forgets the last action on `target` unless it is still submitting
  ## (a form opened again starts idle).
  let at = tracker.indexOf(target)
  if at >= 0 and tracker.entries[at].status != astSubmitting:
    tracker.entries.delete(at)
    tracker.bump()

proc submitting*(tracker: ActionTracker): seq[TrackedAction] =
  ## Tracked: every action still submitting, in the order first sent. What
  ## a surface reads to disable the presses another surface's action still
  ## covers (a test run's start names several tests and platforms, and its
  ## target is the whole request, not one cell).
  discard tracker.revision.val
  for e in tracker.entries:
    if e.status == astSubmitting: result.add e
