## `ActionTracker`: the operator's submitted actions and what became of each
## -- idle, submitting, confirmed, failed with the reason -- shared by the
## viewmodels that send actions (the Changes panel, the inbox, an inbox
## item's page), so a press made on one surface shows the same state on
## every surface that names the same target.
##
## An action's state moves only on the source's answer to
## `AgentHarborDataSource.submitAction`: `submitting` until it answers,
## `confirmed` when it answered with a receipt, `failed` with the source's
## reason otherwise. A source that never answers leaves the action
## `submitting`. Nothing here decides that an action worked.
##
## **One action in flight per target** (`targetOf`: an inbox item, a spec
## card, a session's priority, its viewing heartbeat): a second press on a
## target whose action is still submitting is refused and sends nothing.
##
## **Secrets.** The tracker keeps each action with its secrets forgotten
## (`clearSecrets`): a sudo password reaches the source once, inside the
## submitted action, and is never held here.
##
## **Reacting to settled actions.** Each move of an action's state (sent,
## then confirmed or failed) is recorded as a `SettledAction`, and
## `settled` holds the newest. A surface that acts on the moves themselves,
## not only on the state they leave, reads them from an effect of its own
## (`followSettled`, or by hand: `settledCursor`, then `take` in the
## effect): the effect runs once each write or batch that moved an action
## has ended, and `take` returns every move since the last run, in order,
## so none made inside a batch is lost. The inbox does this to tell its own answers from
## changes it did not cause (auto-switch moves only for the operator's own
## action). The effect is the surface's, made under its owner and disposed
## with it; the tracker keeps no list of its readers. The deprecated
## `listen` is such an effect in a root of its own.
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

type
  ActionStatus* = enum
    astIdle = "idle"
    astSubmitting = "submitting"
    astConfirmed = "confirmed"
    astFailed = "failed"

  TrackedAction* = object
    target*: string
    action*: OperatorAction   ## as submitted, its secrets forgotten
    status*: ActionStatus
    reason*: string           ## astFailed: the source's reason
    message*: string          ## astConfirmed: what the receipt said, if anything

  ActionListener* = proc(entry: TrackedAction) {.closure.}

  SettledAction* = ref object
    ## One move of an action's state, as the tracker recorded it.
    entry*: TrackedAction
      ## The action's entry after the move (`astSubmitting` when it was
      ## sent, `astConfirmed` / `astFailed` when the source answered).
    number*: int
      ## 1 for the tracker's first move, one more for each after; 0 for the
      ## link the chain starts from, which is no move.
    next: SettledAction
      ## The move after this one (nil for the newest).

  SettledCursor* = ref object
    ## Where one reader of a tracker's moves is: the last move it took.
    tracker: ActionTracker
    seen: SettledAction

  ActionTracker* = ref object
    entries: seq[TrackedAction]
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

proc newActionTracker*(): ActionTracker =
  ## A tracker with no action. It makes no reactive root and loads nothing:
  ## it has nothing to end, and lives as long as a surface holds it.
  let start = SettledAction()
  ActionTracker(revision: createSignal(0), newest: start,
                settled: createSignal(start))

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

proc submit*(tracker: ActionTracker; source: AgentHarborDataSource;
             action: OperatorAction;
             done: proc(entry: TrackedAction) {.closure.} = nil): bool =
  ## Hands `action` to `source` and tracks it. False, and nothing is sent,
  ## while an earlier action on the same target is still submitting. `done`
  ## is called once the source answers (never, for a source that does not).
  ## Untracked: the refusal's check reads the tracker's state, but a
  ## submit made from inside an effect does not make that effect re-run
  ## when an action moves.
  let target = action.targetOf
  let t = tracker
  if source.isNil or untrack(proc(): bool = t.inFlight(target)): return false
  var kept = action
  kept.clearSecrets()
  tracker.settle(TrackedAction(target: target, action: kept, status: astSubmitting))
  inc tracker.sent
  source.submitAction(action, proc(answer: DataResult[ActionReceipt]) =
    var entry = TrackedAction(target: target, action: kept)
    if answer.ok:
      entry.status = astConfirmed
      entry.message = answer.value.message
    else:
      entry.status = astFailed
      entry.reason = answer.error
    t.settle(entry)
    if not done.isNil: done(entry))
  true

proc clearSettled*(tracker: ActionTracker) =
  ## Forgets every settled action, keeping those still submitting: what a
  ## source's restart voids.
  var kept: seq[TrackedAction]
  for e in tracker.entries:
    if e.status == astSubmitting: kept.add e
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
