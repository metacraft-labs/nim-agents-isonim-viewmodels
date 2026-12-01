## `SessionComposerVM`: the composer at the foot of an Agent Harbor session's
## tab (CTF-M13 (b)), and which of the inbox's items is held in that tab.
##
## **The composer** sends the operator's next instruction to the session the
## tab shows (`oaSendInstruction`, `POST /api/v1/sessions/{id}/prompt`): a
## follow-up to that session, never a new task. Its Stop asks the server to
## stop the session's turn (`oaStopSession`). Both go through the source's
## `submitAction`, tracked by the shared `ActionTracker`, so the tab shows
## what the source answered and nothing else:
##
## - `Sending…` while the instruction is out; `Sent` once the source
##   answered with a receipt, and the field is emptied (unless the operator
##   typed again meanwhile); `Not sent: <reason>` when the source refused it,
##   the text kept so the operator can send it again;
## - `Stopping…`, `Stop requested`, `Could not stop: <reason>` the same way.
##
## A second Send while an instruction is still out sends nothing (one
## instruction per session in flight: the tracker's target), and an empty
## instruction sends nothing and says why (`validation`).
##
## Interrupt is not here: its route is not published yet (CTF-M13's
## external prerequisite).
##
## **The held card** (`heldItemOf`): the item of the inbox that holds this
## session on the operator: an agent's question or a permission gate. The
## tab shows it between the activity and the composer, as an inbox item's
## page (`InboxItemVM`), the same page the inbox opens.

import std/strutils
import isonim/core/signals
import ./[data_source, action_tracker, inbox_vm]

export action_tracker

const
  InstructionSendingText* = "Sending…"
  InstructionSentText* = "Sent"
  InstructionNotSentPrefix* = "Not sent: "
  StoppingText* = "Stopping…"
  StopRequestedText* = "Stop requested"
  CouldNotStopPrefix* = "Could not stop: "
  EmptyInstructionText* = "Type an instruction first"
  SessionComposerPlaceholder* = "Send the agent an instruction"
  HeldKinds* = {ikBlockedQuestion, ikPermissionGate}
    ## The items that hold a session on the operator and show in its tab.

type
  SessionComposerVM* = ref object
    source: AgentHarborDataSource
    tracker: ActionTracker
    sessionId*: string
    server*: string        ## a fleet session's server; "" for the connected one
    text*: Signal[string]
    validation*: Signal[string]
      ## Why the last Send sent nothing ("" when it sent).

proc newSessionComposerVM*(source: AgentHarborDataSource; sessionId: string;
                           server = ""; tracker: ActionTracker = nil): SessionComposerVM =
  ## The composer of the session `sessionId` (of the fleet server `server`)
  ## over `source`. `tracker` is shared with the tab's other viewmodels (a
  ## new one when nil).
  SessionComposerVM(source: source, sessionId: sessionId, server: server,
                    tracker: (if tracker.isNil: newActionTracker() else: tracker),
                    text: createSignal(""), validation: createSignal(""))

proc tracker*(vm: SessionComposerVM): ActionTracker = vm.tracker

proc sendTarget(vm: SessionComposerVM): string =
  targetOf(sendInstruction(vm.sessionId, "", server = vm.server))

proc stopTarget(vm: SessionComposerVM): string =
  targetOf(stopSession(vm.sessionId, server = vm.server))

proc setText*(vm: SessionComposerVM; text: string) =
  vm.text.val = text
  if vm.validation.val.len > 0 and text.strip.len > 0: vm.validation.val = ""

proc sending*(vm: SessionComposerVM): bool =
  ## Tracked: whether an instruction is out.
  vm.tracker.inFlight(vm.sendTarget)

proc canSend*(vm: SessionComposerVM): bool =
  ## Tracked: something is typed and no instruction is out.
  vm.text.val.strip.len > 0 and not vm.sending

proc send*(vm: SessionComposerVM): bool =
  ## Sends the typed instruction; false, and nothing sent, when nothing is
  ## typed (`validation` says so) or an instruction is still out.
  let typed = vm.text.val
  if typed.strip.len == 0:
    vm.validation.val = EmptyInstructionText
    return false
  vm.validation.val = ""
  let target = vm
  vm.tracker.submit(vm.source, sendInstruction(vm.sessionId, typed, server = vm.server),
    proc(entry: TrackedAction) =
      # Sent: the field starts afresh, unless the operator typed meanwhile.
      if entry.status == astConfirmed and target.text.val == typed:
        target.text.val = "")

proc sendLine*(vm: SessionComposerVM): string =
  ## Tracked: what became of the last instruction ("" before the first).
  let e = vm.tracker.entryOf(vm.sendTarget)
  case e.status
  of astIdle: ""
  of astSubmitting: InstructionSendingText
  of astConfirmed: InstructionSentText
  of astFailed: InstructionNotSentPrefix & e.reason

proc sendFailed*(vm: SessionComposerVM): bool =
  ## Tracked: the last instruction was refused (its line in the error role).
  vm.tracker.statusOf(vm.sendTarget) == astFailed

proc stopping*(vm: SessionComposerVM): bool =
  vm.tracker.inFlight(vm.stopTarget)

proc stop*(vm: SessionComposerVM): bool =
  ## Asks the server to stop the session's turn; false while a stop is out.
  vm.tracker.submit(vm.source, stopSession(vm.sessionId, server = vm.server))

proc stopLine*(vm: SessionComposerVM): string =
  ## Tracked: what became of the last stop ("" before the first).
  let e = vm.tracker.entryOf(vm.stopTarget)
  case e.status
  of astIdle: ""
  of astSubmitting: StoppingText
  of astConfirmed: StopRequestedText
  of astFailed: CouldNotStopPrefix & e.reason

proc stopFailed*(vm: SessionComposerVM): bool =
  vm.tracker.statusOf(vm.stopTarget) == astFailed

proc heldItemOf*(inbox: InboxVM; server, sessionId: string):
    tuple[found: bool, item: InboxItem] =
  ## Tracked: the first item, in the server's order, that holds the session
  ## `sessionId` (of the fleet server `server`, "" for the connected one) on
  ## the operator (`HeldKinds`); not found when none does.
  for item in inbox.items:
    if item.kind in HeldKinds and item.session.id == sessionId and
        item.server == server:
      return (true, item)
