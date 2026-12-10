## The inbox viewmodel (`InboxVM`): the server's order kept after every
## event, Previous and Next over a cursor the source keeps (the milestone's
## "Prev/Next over a fixture cursor"), the empty inbox with both disabled,
## auto-switch moving only for the operator's own answer, the count and its
## inks, the position, the explanation strip, the load states and the tab a
## step asks for.
##
## Test doubles, and why each is justified:
##
## - `ScriptedActionSource` is the prototypes' production source for the
##   inbox: it holds an invented inbox, keeps the cursor with the server's
##   rules (nim-agents' `walkNext` / `walkPrev`, with the targets of the next
##   presses from `aheadOf`) and answers actions from a script. A real server's inbox cursors are not served yet, and the
##   prototypes may not write to a server, so no live source exists to test
##   against; this source is the one every story uses.
## - `PendingDataSource` and `FailingDataSource` are the seam's state
##   sources: a server that does not answer, and one that fails.
## - The package's stand-in source (`stand_in_sources.nim`, through
##   `threeItems`), standing in front of that scripted source, holds its
##   cursor answers back until the test releases them (`slCursorPost`): a
##   server that has not answered yet, which is the only way to show that a
##   press does not wait for its answer. Failing them (`failing`), it
##   refuses every cursor post, as a server that is down would. It holds the
##   reads of the inbox the same way (`slInboxRead`), the only way to put a
##   stream's resync before the first read's answer, and an item page's
##   detail as well (`slItemDetail`), the only way to time a page's
##   readiness mark the inbox made while its load is out. Each held call is
##   answered with the scripted source's answer at the moment it is
##   released.
## - The settled-actions cases hold the source's answers with its own
##   script (`neverAnswered`, then `script.settle`), the only way to put an
##   answer, the inbox event it causes and other actions' answers inside
##   one batch. The tracker's own cases also use `FailingDataSource`, which
##   answers every action at once and keeps nothing, so thousands of
##   actions can be sent without the source growing.
## - nim-everywhere's `FakeAsyncContext` is the inbox's one clock: it counts
##   the loading line's seconds and times the readiness marks of the inbox
##   and of the pages it makes, and their heartbeat; nothing reads wall time.
##
## Expected values are written out by hand from the invented inboxes'
## documented order (`synthetic_inbox.nim`), never computed through the
## reducer or the cursor rule.

import std/[strutils, unittest]
import isonim/core/[owner, signals, batch, graph]
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels

proc ids(vm: InboxVM): seq[string] =
  for item in vm.items: result.add item.id

proc ids(snapshot: InboxSnapshot): seq[string] =
  for item in snapshot.items: result.add item.id

proc firstItems(n: int): InboxSnapshot =
  ## The populated inbox's first `n` items.
  result = populatedInbox()
  result.items.setLen n

proc populated(): ScriptedActionSource =
  ScriptedActionSource(inboxFixture("populated"))

proc resync(source: ScriptedActionSource) =
  ## The stream's first frame after it connects, as every server sends it.
  discard source.noticeSubscribers.broadcast(
    success(InboxNotice(kind: inResync)))

proc threeItems(holding: set[StandInLoad] = {}; failing: set[StandInLoad] = {};
                failure = ""): StandInDataSource =
  ## The populated inbox's first three items in a scripted source, behind the
  ## stand-in source holding or failing the loads asked.
  let base = ScriptedActionSource(inboxSource(firstItems(3), inboxDetails(),
                                              "three items"))
  let scripted = ScriptedActionSource(label: base.label, effects: true,
    script: newActionScript(), inbox: base.inbox, details: base.details)
  newStandInDataSource(standInSourceParams(label = base.label, over = scripted,
    holding = holding, failing = failing, failure = failure))

proc inner(source: StandInDataSource): ScriptedActionSource =
  ## The scripted source the stand-in stands in front of.
  ScriptedActionSource(source.over)

proc resync(source: StandInDataSource) = source.inner.resync()

proc resetSubscribers(source: StandInDataSource): var Subscribers[StreamReset] =
  source.inner.resetSubscribers

proc setCursor(source: StandInDataSource; name: string; cursor: InboxCursor) =
  source.inner.setCursor(name, cursor)

proc answerRead(source: StandInDataSource; at: int) =
  ## Answers the read at `at` with the cursor as the source holds it now.
  source.heldInboxReads.release(at)

proc answerDetail(source: StandInDataSource; at: int) =
  ## Answers the held detail at `at` as the source holds it now.
  source.heldItemDetails.release(at)

const
  P = PermissionItem
  Q = QuestionItem
  E = EndedTurnItem
  L = LoginItem
  F = FeedbackItem

proc resolvedEvent(id: string; order: openArray[string]): InboxEvent =
  var refs: seq[InboxItemRef]
  for o in order: refs.add InboxItemRef(id: o)
  InboxEvent(kind: ieResolved, target: InboxItemRef(id: id), hasOrder: true, order: refs)

suite "the server's order":
  test "the rows are the source's order, unchanged, after every event":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      check vm.ids == @[P, Q, E, L, F]
      check vm.ids == source.inbox.ids
      # A low item moved to the top by the server, an item added in the
      # middle, an update with no order, a resolution: the rows follow each.
      discard source.sendInbox(InboxEvent(kind: ieReordered, hasOrder: true,
        order: @[InboxItemRef(id: F), InboxItemRef(id: P), InboxItemRef(id: Q),
                 InboxItemRef(id: E), InboxItemRef(id: L)]))
      check vm.ids == @[F, P, Q, E, L]
      var arriving = source.inbox.items[2]
      arriving.id = "inbox-item-new"
      arriving.position = 2
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: arriving))
      check vm.ids == @[F, "inbox-item-new", P, Q, E, L]
      var updated = source.inbox.items[0]
      updated.effectivePriority = ipUrgent
      discard source.sendInbox(InboxEvent(kind: ieUpdated, item: updated))
      check vm.ids == @[F, "inbox-item-new", P, Q, E, L]
      discard source.sendInbox(resolvedEvent(P, [F, "inbox-item-new", Q, E, L]))
      check vm.ids == @[F, "inbox-item-new", Q, E, L]
      check vm.ids == source.inbox.ids
      vm.dispose()
      disposeRoot()

  test "the count, its inks, the title and the rows' words":
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(populated())
      vm.load()
      check vm.count == 5
      check vm.blockedCount == 4      # everything but the feedback request
      check vm.feedbackCount == 1
      check vm.countText == "5 waiting"
      check vm.controlTitle == "5 tasks need input"
      check vm.positionText == "5 waiting"   # nothing on screen yet
      check vm.items[0].kindWord == "asks for permission"
      check vm.items[1].priorityChip == "high, raised"
      check vm.warmthOf(InboxItemRef(id: P), InboxT0) == "warm 3:12"
      check vm.warmthOf(InboxItemRef(id: P), InboxT0 + 12_000) == "warm 3:00"
      check vm.warmthOf(InboxItemRef(id: E), InboxT0) == "expiring"
      check vm.warmthOf(InboxItemRef(id: F), InboxT0) == ""
      check vm.explanationOf(InboxItemRef(id: E)) == "Waiting longest of the normal items."
      vm.dispose()
      disposeRoot()

  test "test_inbox_vm_pending_count: a session's feedback requests are counted by the viewmodel":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      let session4 = sessionIdOf(4)
      check vm.pendingFeedbackCount("", session4) == 1
      check vm.pendingFeedbackText(InboxItemRef(id: F)) == "Needs Follow-up"
      # Rows of other kinds carry no mark, and neither does an unknown item.
      for id in [P, Q, E, L, "inbox-item-none"]:
        check vm.pendingFeedbackText(InboxItemRef(id: id)) == ""
      # A second request of the same session arrives: both rows say so.
      var second = source.inbox.items[4]
      second.id = "inbox-item-feedback-2"
      second.position = 6
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: second))
      check vm.pendingFeedbackCount("", session4) == 2
      check vm.pendingFeedbackText(InboxItemRef(id: F)) == "2 pending"
      check vm.pendingFeedbackText(InboxItemRef(id: "inbox-item-feedback-2")) == "2 pending"
      # A question of that same session is not a feedback request: its row
      # carries no mark, and it is not counted.
      var question = source.inbox.items[0]
      check question.kind != ikAsyncFeedback
      question.id = "inbox-item-question-4"
      question.session = source.inbox.items[4].session
      question.position = 9
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: question))
      check vm.pendingFeedbackText(InboxItemRef(id: "inbox-item-question-4")) == ""
      check vm.pendingFeedbackCount("", session4) == 2
      # Another session's request, and the same session id on another
      # server, are counted apart.
      var other = source.inbox.items[4]
      other.id = "inbox-item-feedback-3"
      other.session.id = sessionIdOf(2)
      other.position = 7
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: other))
      var remote = source.inbox.items[4]
      remote.id = "inbox-item-feedback-4"
      remote.server = "relay-lab"
      remote.position = 8
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: remote))
      check vm.pendingFeedbackCount("", session4) == 2
      check vm.pendingFeedbackCount("", sessionIdOf(2)) == 1
      check vm.pendingFeedbackCount("relay-lab", session4) == 1
      check vm.pendingFeedbackText(InboxItemRef(id: "inbox-item-feedback-3")) ==
        "Needs Follow-up"
      check vm.pendingFeedbackText(InboxItemRef(server: "relay-lab",
                                                id: "inbox-item-feedback-4")) ==
        "Needs Follow-up"
      # One is answered elsewhere: the count follows the inbox.
      var order: seq[InboxItemRef]
      for item in source.inbox.items:
        if item.id != F: order.add item.refOf
      discard source.sendInbox(InboxEvent(kind: ieResolved, target: InboxItemRef(id: F),
                                          hasOrder: true, order: order))
      check vm.pendingFeedbackCount("", session4) == 1
      check vm.pendingFeedbackText(InboxItemRef(id: "inbox-item-feedback-2")) ==
        "Needs Follow-up"
      vm.dispose()
      disposeRoot()

suite "Previous and Next over a fixture cursor":
  test "Next goes to the top excluding the item on screen; Previous walks back the visited stack":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(inboxSource(firstItems(3),
                                                    inboxDetails(), "three items"))
      let vm = newInboxVM(source)
      vm.load()
      check vm.canNext
      check vm.canPrev                  # Previous wraps to the last item
      check vm.next()
      check vm.current.val.id == P
      check vm.positionText == "1 of 3"
      check vm.requestedSession.val == sessionIdOf(3)
      check vm.next()
      check vm.current.val.id == Q
      check vm.positionText == "2 of 3"
      # Next again: the top of the order excluding the question is the
      # permission gate, already visited -- offered again because it is on top.
      check vm.next()
      check vm.current.val.id == P
      check vm.canPrev
      # Previous returns along the items visited (the question, then the
      # permission gate), not to the order's neighbour.
      check vm.prev()
      check vm.current.val.id == Q
      check vm.requestedSession.val == sessionIdOf(1)
      check vm.prev()
      check vm.current.val.id == P
      # Nothing left on the stack: Previous wraps to the last item.
      check vm.canPrev
      check vm.prev()
      check vm.current.val.id == E
      check vm.positionText == "3 of 3"
      check vm.requests.val == 6
      vm.dispose()
      disposeRoot()

  test "a second viewmodel on the same cursor name continues from the same item":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let first = newInboxVM(source)
      first.load()
      check first.next()
      check first.next()
      check first.current.val.id == Q
      let second = newInboxVM(source)
      second.load()
      check second.current.val.id == Q
      check second.canPrev
      check second.next()
      check second.current.val.id == P
      # Another cursor name is another walk.
      let other = newInboxVM(source, cursorName = "triage")
      other.load()
      check other.current.val.isNone
      check other.canPrev               # Previous wraps; its walk is its own
      first.dispose()
      second.dispose()
      other.dispose()
      disposeRoot()

  test "a story opened mid-walk shows its place and its explanation strip after a step":
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(inboxFixture("cursor-middle"))
      vm.load()
      check vm.current.val.id == E
      check vm.positionText == "3 of 5"
      check vm.canPrev
      check vm.explanationStrip == ""    # not reached through a step here
      check vm.prev()
      check vm.current.val.id == Q
      check vm.explanationStrip ==
        "2 of 5 \xC2\xB7 Raised: its model cache is warm for three more minutes."
      vm.dispose()
      disposeRoot()

  test "with no items, Next and Prev are disabled and ask the source nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      check vm.next()
      check vm.next()
      check vm.canPrev
      # Everything is answered elsewhere: the cursor still holds a visited
      # stack, and both buttons are disabled anyway.
      for id in [P, Q, E, L, F]:
        var rest: seq[string]
        for item in source.inbox.items:
          if item.id != id: rest.add item.id
        discard source.sendInbox(resolvedEvent(id, rest))
      check source.cursorOf("default").visited.len == 1
      check vm.isEmpty
      check vm.notice == EmptyInboxText
      check vm.positionText == ""
      check not vm.canNext
      check not vm.canPrev
      let moves = vm.moveCount
      check not vm.next()
      check not vm.prev()
      check vm.moveCount == moves
      vm.dispose()
      let empty = newInboxVM(inboxFixture("empty"))
      empty.load()
      check empty.isEmpty and not empty.canNext and not empty.canPrev
      check not empty.next()
      check empty.moveCount == 0
      check empty.countText == ""
      check empty.controlTitle == "No input required"
      empty.dispose()
      disposeRoot()

suite "a resync before the first read answers":
  test "the inbox is read again once the load lands, and the targets wait for that read":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      check vm.state.val == asLoading
      check source.heldInboxReads.len == 1
      source.resync()              # the stream connected before the read answered
      check source.heldInboxReads.len == 1  # nothing is read while loading
      source.answerRead(0)
      check vm.state.val == asReady
      check source.heldInboxReads.len == 2  # the read the resync asked for
      check not vm.heldAhead.known # a press now waits for it
      source.answerRead(1)
      check vm.heldAhead.known
      check vm.heldAhead.next.len == 3
      vm.dispose()
      disposeRoot()

  test "without a resync, the load's read is the only one":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.state.val == asReady
      check source.heldInboxReads.len == 1
      check vm.heldAhead.known
      vm.dispose()
      disposeRoot()

suite "a press never waits on the server":
  test "Next and Prev switch before the source answers; a press past the targets held waits":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost})
      let vm = newInboxVM(source)
      vm.load()
      # Three presses switch at once, with nothing answered.
      check vm.next()
      check vm.current.val.id == P
      check vm.requestedSession.val == sessionIdOf(3)
      check vm.next()
      check vm.current.val.id == Q
      check vm.next()
      check vm.current.val.id == P
      check not vm.cursorPending.val
      check vm.inFlight == 3
      check source.heldCursorPosts.pending == 3
      # The fourth goes beyond the three targets the read held: it waits.
      check vm.next()
      check vm.cursorPending.val
      check vm.current.val.id == P
      check vm.inFlight == 4
      # The posts went out in the order pressed, each with the item switched
      # to, and the waiting one with none.
      check source.heldCursorPosts.request(0).post.landedOn == P
      check source.heldCursorPosts.request(1).post.landedOn == Q
      check source.heldCursorPosts.request(2).post.landedOn == P
      check source.heldCursorPosts.request(3).post.landedOn == ""
      check source.heldCursorPosts.request(0).post.direction == pdNext
      # The server answers: the waiting press lands where the server put it
      # (from P, the top excluding P is Q).
      source.heldCursorPosts.releasePending()
      check not vm.cursorPending.val
      check vm.inFlight == 0
      check vm.current.val.id == Q
      check vm.moveCount == 4
      vm.dispose()
      disposeRoot()

  test "a second viewmodel on the same cursor follows a step made in the first":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let first = newInboxVM(source)
      let second = newInboxVM(source)
      first.load()
      second.load()
      check first.next()
      check first.current.val.id == P
      check second.current.val.id == P
      check second.requestedSession.val == first.requestedSession.val
      check second.moveCount == 0
      # The other device goes back: nothing was visited before P, so Previous
      # wraps to the last item, and the first follows.
      check second.prev()
      check second.current.val.id == F
      check first.current.val.id == F
      first.dispose()
      second.dispose()
      disposeRoot()

  test "a refused post releases the press, says why, and leaves the screen where it went":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(failing = {slCursorPost},
        failure = "POST /api/v1/inbox/cursors/default answered 503")
      let vm = newInboxVM(source)
      vm.load()
      check vm.next()
      check vm.current.val.id == P
      check "503" in vm.cursorError.val
      check not vm.cursorPending.val
      check vm.inFlight == 0
      vm.dispose()
      disposeRoot()

suite "auto-switch":
  test "the operator's own answer moves on and focuses the next input; with it off nothing moves":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      check vm.next()
      check vm.current.val.id == P
      # Off: answering leaves the page where it is.
      check vm.page.choosePermission("allow_once")
      check vm.ids == @[Q, E, L, F]
      check vm.current.val.id == P
      check vm.positionText == "4 waiting"
      check vm.page.phaseText == AnswerSentText
      check vm.focusRequests.val == 0
      # On: Next, answer, and on to the next item by itself.
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == Q
      vm.page.setText("Keep it behind a flag.")
      check vm.page.submit()
      check vm.current.val.id == E
      check vm.positionText == "1 of 3"
      check vm.focusRequests.val == 1
      check vm.requestedSession.val == sessionIdOf(2)
      check source.record.len == 2
      vm.dispose()
      disposeRoot()

  test "an item answered elsewhere, a failed answer and typing never move it":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      # Answered on another front-end: not the operator's own action.
      discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
      check vm.current.val.id == P
      check vm.focusRequests.val == 0
      # A failed answer: the item stays, and so does the page.
      check vm.next()
      check vm.current.val.id == Q
      source.script.setRule(oaAnswerQuestion, failedWith("the session ended"))
      vm.page.setText("Keep it behind a flag.")
      check vm.page.submit()
      check vm.page.phaseText == AnswerFailedText & ": the session ended"
      check vm.current.val.id == Q
      check vm.ids == @[Q, E, L, F]
      # Typing: the operator's own answer leaves the inbox, and the page holds.
      source.script.setRule(oaAnswerQuestion, confirmed())
      vm.setTyping(true)
      vm.page.setText("Keep it behind a flag.")
      check vm.page.submit()
      check vm.ids == @[E, L, F]
      check vm.current.val.id == Q
      check vm.focusRequests.val == 0
      # The move held back by typing is dropped, not made once typing stops:
      # the next change, one the operator did not cause, moves nothing.
      vm.setTyping(false)
      var later = source.inbox.items[0]
      later.explanation = "Still waiting."
      discard source.sendInbox(InboxEvent(kind: ieUpdated, item: later))
      check vm.explanationOf(InboxItemRef(id: E)) == "Still waiting."
      check vm.current.val.id == Q
      check vm.focusRequests.val == 0
      vm.dispose()
      disposeRoot()

  test "an answer sent with auto-switch off never moves it later, when auto-switch is turned on":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      check vm.next()
      check vm.page.choosePermission("allow_once")
      check vm.ids == @[Q, E, L, F]
      check vm.current.val.id == P
      # Auto-switch on afterwards, then a change the operator did not cause:
      # the answer that left the page was decided on when it left.
      vm.setAutoSwitch(true)
      discard source.sendInbox(resolvedEvent(F, [Q, E, L]))
      check vm.ids == @[Q, E, L]
      check vm.current.val.id == P
      check vm.focusRequests.val == 0
      check vm.moveCount == 1
      vm.dispose()
      disposeRoot()

  test "an item that arrives never takes the screen, even with auto-switch on":
    # Auto-switch moves only after the operator's own answer; an arrival is
    # the server's change, so it adds a row and nothing else: no step, no tab
    # asked for, no input focused -- whether nothing is on screen yet or the
    # operator is reading an item.
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      let tabBefore = vm.requestedSession.val
      # Nothing on screen: the arrival is listed at the top and stays a row.
      var first = source.inbox.items[1]
      first.id = "inbox-item-arrived-1"
      first.position = 1
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: first))
      check vm.ids == @["inbox-item-arrived-1", P, Q, E, L, F]
      check vm.current.val.isNone
      check vm.moveCount == 0
      check vm.focusRequests.val == 0
      check vm.requestedSession.val == tabBefore
      # Reading an item: a second arrival above it moves nothing.
      check vm.next()
      check vm.current.val.id == "inbox-item-arrived-1"
      check vm.next()
      check vm.current.val.id == P
      let moves = vm.moveCount
      let tab = vm.requestedSession.val
      check tab == sessionIdOf(3)
      var second = source.inbox.items[2]
      second.id = "inbox-item-arrived-2"
      second.position = 1
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: second))
      check vm.ids == @["inbox-item-arrived-2", "inbox-item-arrived-1", P, Q, E, L, F]
      check vm.current.val.id == P
      check vm.moveCount == moves
      check vm.focusRequests.val == 0
      check vm.requestedSession.val == tab
      vm.dispose()
      disposeRoot()

  test "test_inbox_vm_item_hint: with items and nothing on screen the page's place holds the hint, and nothing opens":
    # The hint is the reader's cue to choose; asking for it opens nothing.
    # It goes once an item is on screen (with pages or without: a host
    # without pages opens the item's session), and never shows with nothing
    # waiting or before the inbox is read.
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      check not vm.wantsItemHint    # not loaded yet
      vm.load()
      check vm.wantsItemHint
      check vm.wantsItemHint        # asking twice still opens nothing
      check vm.current.val.isNone
      check vm.page.isNil
      check vm.moveCount == 0
      check vm.requests.val == 0
      check vm.next()
      check not vm.wantsItemHint
      check not vm.page.isNil
      vm.dispose()
      let noPages = newInboxVM(populated())
      noPages.load()
      check noPages.wantsItemHint
      check noPages.next()
      check noPages.page.isNil
      check not noPages.wantsItemHint
      noPages.dispose()
      let empty = newInboxVM(inboxFixture("empty"), showPages = true)
      empty.load()
      check empty.isEmpty
      check not empty.wantsItemHint
      empty.dispose()
      let waiting = newInboxVM(newPendingDataSource(), showPages = true)
      waiting.load()
      check not waiting.wantsItemHint
      waiting.dispose()
      disposeRoot()

  test "it stops at the end of the inbox":
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(inboxSource(firstItems(1),
                                                    inboxDetails(), "one item"))
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      let moves = vm.moveCount
      check vm.page.choosePermission("allow_once")
      check vm.isEmpty
      check vm.current.val.id == P
      check vm.moveCount == moves
      check vm.focusRequests.val == 0
      vm.dispose()
      disposeRoot()

suite "load states and restarts":
  test "loading counts its seconds, an error keeps its reason, a degraded server is named":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let pending = newPendingDataSource()
      let loading = newInboxVM(pending)
      loading.load()
      check loading.state.val == asLoading
      check loading.notice == InboxLoadingNotice
      clock.advance(7_000)
      check loading.notice == InboxLoadingNotice & " (7s)"
      check pending.pendingInbox.len == 1
      loading.dispose()
      let failing = newInboxVM(inboxFixture("error"))
      failing.load()
      check failing.state.val == asError
      check failing.error.val == InboxErrorText
      check failing.notice == ""
      check not failing.canNext
      failing.dispose()
      let fleet = newInboxVM(inboxFixture("fleet"))
      fleet.load()
      check fleet.degradedText == @["Incomplete: orbit-west could not be read (connection refused)"]
      check fleet.items[1].server == "relay-lab"
      fleet.dispose()
      disposeRoot()

  test "a reset reloads the inbox and keeps auto-switch":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check vm.state.val == asReady
      check vm.current.val.id == P     # the source's cursor, read again
      check vm.autoSwitch.val
      check vm.ids == @[P, Q, E, L, F]
      vm.dispose()
      disposeRoot()

  test "a held item and an unknown kind are listed in their place":
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(inboxFixture("manager-held"))
      vm.load()
      check vm.ids == @[P, "inbox-item-budget", Q]
      check vm.items[1].kind == ikUnknown
      check vm.items[1].kindWord == "budget approval"
      check vm.items[0].holderText == "with the Manager"
      check vm.items[2].holderText == "needs you"
      vm.dispose()
      disposeRoot()

suite "the long inbox":
  test "every one of its forty items has a page, and one far down loads it":
    # The hosts' keyboard stories put the item on screen far down the long
    # list (`InboxLongKeyboard`): every item there must have a page to show.
    createRoot proc(disposeRoot: proc()) =
      let source = ScriptedActionSource(inboxFixture("long"))
      let order = source.inbox.orderOf
      check order.len == 40
      var pages: seq[string]
      for d in source.details: pages.add d.itemId
      check pages == source.inbox.ids
      source.setCursor("default", InboxCursor(current: order[31], visited: order[0 .. 30]))
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      check vm.current.val.id == order[31].id
      check not vm.page.isNil
      check vm.page.state.val == asReady
      check vm.prev()
      check vm.current.val.id == order[30].id
      check vm.page.state.val == asReady
      vm.dispose()
      disposeRoot()

suite "reads and presses with answers still out":
  # Every read of the inbox (the load's and each reread) is asked once, as a
  # new read that is never asked again, so no read can move away and back:
  # there is no question that returns, and the cases below cover an older
  # read's answer inside the batch of a newer one, a reload in a batch, a
  # failed reload or reread then an older answer, and a disposal with reads
  # and posts out. A press's post is the cursor's own: it is answered in
  # order and superseded by nothing but a restart.

  test "a read answered after the inbox was disposed moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      let before = vm.revision.val
      vm.dispose()
      source.answerRead(0)
      check vm.revision.val == before
      check vm.count == 0
      check vm.current.val.isNone
      # A reread still out at the disposal, likewise.
      let other = newInboxVM(source)
      other.load()
      source.answerRead(1)
      check other.count == 3
      source.resync()
      check source.heldInboxReads.len == 3
      let shown = other.revision.val
      other.dispose()
      source.answerRead(2)
      check other.revision.val == shown
      disposeRoot()

  test "a post answered after the inbox was disposed moves nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost})
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      check vm.next()
      check vm.next()
      check vm.next()
      check vm.next()              # past the targets held: it waits
      check vm.cursorPending.val
      check vm.current.val.id == P
      let before = vm.revision.val
      vm.dispose()
      source.heldCursorPosts.releasePending()             # the waiting press's answer would move it
      check vm.current.val.id == P
      check vm.revision.val == before
      check vm.page.isNil
      disposeRoot()

  test "a post answered after a second load still reconciles its press":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost})
      let vm = newInboxVM(source)
      vm.load()
      check vm.next()
      check vm.next()
      check vm.next()
      check vm.next()              # waits
      check vm.inFlight == 4
      vm.load()                    # the host loads again: the cursor stays
      check vm.state.val == asReady
      source.heldCursorPosts.releasePending()
      check vm.inFlight == 0
      check not vm.cursorPending.val
      check vm.current.val.id == Q # where the server put the waiting press
      # A restart replaces the cursor: the answers of the posts sent before
      # it, a press that waited among them, move nothing, and none is taken
      # as the answer to the new cursor's post.
      check vm.next()
      check vm.next()
      check vm.next()
      check vm.next()              # waits
      check vm.cursorPending.val
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check vm.inFlight == 0
      check not vm.cursorPending.val
      check vm.next()
      check vm.inFlight == 1
      let shown = vm.current.val
      let requests = vm.requests.val
      check source.heldCursorPosts.pending == 5
      for _ in 1 .. 4: source.heldCursorPosts.releaseNext()   # the posts sent before it
      check vm.inFlight == 1
      check vm.current.val == shown
      check vm.requests.val == requests
      source.heldCursorPosts.releasePending()
      check vm.inFlight == 0
      vm.dispose()
      disposeRoot()

  test "rereads asked inside one batch send one read, when the batch ends":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.state.val == asReady
      batch proc() =
        source.resync()
        source.resync()
        check source.heldInboxReads.len == 1  # nothing is sent inside the batch
        check vm.state.val == asReady
      check source.heldInboxReads.len == 2
      source.answerRead(1)
      check vm.heldAhead.known
      # A load in a batch is sent when the batch ends too, after its feeds
      # are open.
      batch proc() =
        vm.load()
        check vm.state.val == asLoading
        check source.heldInboxReads.len == 2
      check source.heldInboxReads.len == 3
      source.answerRead(2)
      check vm.state.val == asReady
      vm.dispose()
      disposeRoot()

  test "an older read's answer delivered in the batch that asks a newer one writes nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      source.resync()
      check source.heldInboxReads.len == 2
      # A newer reread and the older one's answer, in one batch.
      let before = vm.revision.val
      batch proc() =
        source.resync()
        source.answerRead(1)
      check vm.revision.val == before
      check source.heldInboxReads.len == 3
      source.answerRead(2)
      check vm.revision.val > before
      # A restart and an older reread's answer, in one batch.
      source.resync()
      check source.heldInboxReads.len == 4
      batch proc() =
        discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
        source.answerRead(3)
      check vm.state.val == asLoading
      check vm.count == 0
      check vm.current.val.isNone
      check source.heldInboxReads.len == 5
      source.answerRead(4)
      check vm.state.val == asReady
      check vm.count == 3
      vm.dispose()
      disposeRoot()

  test "a reload and a reread inside a batch, with a source that answers while it is called":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      check vm.next()
      check vm.current.val.id == P
      batch proc() =
        discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check vm.state.val == asReady
      check vm.current.val.id == P   # the source's cursor, read again
      check vm.ids == @[P, Q, E, L, F]
      batch proc() =
        source.resync()
      check vm.state.val == asReady
      check vm.heldAhead.known
      check vm.ids == @[P, Q, E, L, F]
      vm.dispose()
      disposeRoot()

  test "a failed reload or reread, then an older read's answer, writes nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      # A reread fails while an older one is still out.
      source.resync()
      source.resync()
      check source.heldInboxReads.len == 3
      source.heldInboxReads[2](failure[InboxRead]("GET /api/v1/inbox answered 503"))
      check vm.state.val == asReady
      check vm.cursorError.val == "GET /api/v1/inbox answered 503"
      let shown = vm.revision.val
      source.answerRead(1)
      check vm.revision.val == shown
      # The reload fails while a reread is still out.
      source.resync()
      check source.heldInboxReads.len == 4
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check source.heldInboxReads.len == 5
      source.heldInboxReads[4](failure[InboxRead]("GET /api/v1/inbox answered 503"))
      check vm.state.val == asError
      check vm.error.val == "GET /api/v1/inbox answered 503"
      source.answerRead(3)
      check vm.state.val == asError
      check vm.count == 0
      check vm.cursorError.val == ""
      vm.dispose()
      disposeRoot()

  test "the item page made by a read stays alive across the next read":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.setCursor("default", InboxCursor(current: InboxItemRef(id: Q)))
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      check vm.current.val.id == Q
      let page = vm.page
      check not page.isNil
      check page.state.val == asReady
      source.resync()              # a reread: the item on screen stays
      check vm.page == page
      check not page.isDisposed
      vm.dispose()
      check page.isDisposed
      disposeRoot()

  test "the item page a press shows outlives the owner the press was made under":
    # A press made under an owner that is disposed before the viewmodel
    # is: the page it shows is the viewmodel's, so it stays alive until the
    # viewmodel moves away from it or is disposed.
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.setCursor("default", InboxCursor(current: InboxItemRef(id: Q)))
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      var page: InboxItemVM
      createRoot proc(disposeHandler: proc()) =
        check vm.next()
        page = vm.page
        disposeHandler()
      check not page.isNil
      check vm.page == page
      check not page.isDisposed
      vm.dispose()
      check page.isDisposed
      disposeRoot()

suite "reads and presses: batches, reloads and restarts together":
  # Orderings the cases above do not reach: a notice and a load inside one
  # batch (either order), posts still out across a load and then a restart,
  # and the item pages' place under the viewmodel across many moves.

  test "a resync after a load inside one batch still reads the inbox again":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.state.val == asReady
      batch proc() =
        vm.load()
        source.resync()            # the load's read may predate the stream
      check source.heldInboxReads.len == 2
      check vm.state.val == asLoading
      source.answerRead(1)
      check vm.state.val == asReady
      check source.heldInboxReads.len == 3  # the reread the resync asked for
      check not vm.heldAhead.known
      source.answerRead(2)
      check vm.state.val == asReady
      check vm.heldAhead.known
      vm.dispose()
      disposeRoot()

  test "a load after a reread inside one batch is the load's read":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      batch proc() =
        source.resync()
        vm.load()
      check source.heldInboxReads.len == 2
      check vm.state.val == asLoading
      source.heldInboxReads[1](failure[InboxRead]("GET /api/v1/inbox answered 503"))
      check vm.state.val == asError
      check vm.error.val == "GET /api/v1/inbox answered 503"
      check vm.cursorError.val == ""
      vm.dispose()
      disposeRoot()

  test "posts still out across a load and then a restart move nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost})
      let vm = newInboxVM(source)
      vm.load()
      check vm.next()
      check vm.next()
      check vm.next()
      check vm.next()              # waits
      check vm.cursorPending.val
      vm.load()
      check vm.cursorPending.val   # a load keeps the cursor and its posts
      check vm.inFlight == 4
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check vm.inFlight == 0
      check not vm.cursorPending.val
      # One press of the new cursor out, then every answer in the order
      # sent: the four older ones are the replaced cursor's and move
      # nothing; only the last is reconciled.
      check vm.next()
      check vm.inFlight == 1
      check source.heldCursorPosts.pending == 5
      source.heldCursorPosts.releasePending()
      check vm.inFlight == 0
      check not vm.cursorPending.val
      check vm.cursorError.val == ""
      # The server applied all five; the screen follows it.
      let other = newInboxVM(source)
      other.load()
      check vm.current.val == other.current.val
      other.dispose()
      vm.dispose()
      disposeRoot()

  test "the item pages live under the viewmodel, one at a time, however often it moves":
    var host: OwnerBase
    createRoot proc(disposeRoot: proc()) =
      host = getOwner()
      let source = populated()
      source.setCursor("default", InboxCursor(current: InboxItemRef(id: Q)))
      let vm = newInboxVM(source, showPages = true)
      check host.owned.len == 1
      let vmRoot = host.owned[0]
      vm.load()
      check not vm.page.isNil
      let settled = vmRoot.owned.len
      var pages: seq[InboxItemVM]
      for _ in 1 .. 12:
        check vm.next()
        pages.add vm.page
        source.resync()
      check vmRoot.owned.len == settled
      for p in pages[0 ..< pages.len - 1]: check p.isDisposed
      check not vm.page.isDisposed
      vm.dispose()
      check vm.page.isNil or vm.page.isDisposed
      for p in pages: check p.isDisposed
      disposeRoot()

suite "readiness marks":
  test "the inbox's readiness mark, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var marks: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      clock.advance(10)
      marks.add vm.readiness.completeAt("inbox")     # -1: not yet
      source.answerRead(0)
      marks.add vm.readiness.firstAt("inbox")        # 10, first and whole at once
      marks.add vm.readiness.completeAt("inbox")     # 10
      source.resync()
      clock.advance(5)
      source.answerRead(1)                           # a reread adds none
      marks.add vm.readiness.completeAt("inbox")     # 10
      # A restart starts them again; a replaced load's answer and a failed
      # read mark nothing.
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      discard source.resetSubscribers.broadcast(success(StreamReset(reason: "test")))
      check source.heldInboxReads.len == 4
      source.answerRead(2)                           # the replaced load's
      marks.add vm.readiness.completeAt("inbox")     # -1
      source.heldInboxReads[3](failure[InboxRead]("GET /api/v1/inbox answered 503"))
      marks.add vm.readiness.completeAt("inbox")     # -1: failed
      check vm.state.val == asError
      vm.dispose()
      disposeRoot()
    check marks == @[-1'i64, 10, 10, 10, -1, -1]

suite "one clock: nim-everywhere's":
  test "the loading line, built with no clock, counts its seconds on the installed one, and a view sees each":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var seen: seq[string]
    var seenAtDispose: int
    var left = -1
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(newPendingDataSource())
      createEffect proc() = seen.add vm.notice()
      vm.load()
      clock.advance(999)
      clock.advance(1)
      clock.advance(2_500)
      check vm.notice == InboxLoadingNotice & " (3s)"
      vm.dispose()
      seenAtDispose = seen.len
      clock.advance(5_000)
      left = clock.scheduled.len
      disposeRoot()
    check seen == @["", InboxLoadingNotice,
                    InboxLoadingNotice & " (1s)", InboxLoadingNotice & " (2s)",
                    InboxLoadingNotice & " (3s)"]
    check seen.len == seenAtDispose     # no second is counted once disposed
    check left == 0                     # and nothing is left scheduled

  test "the count stops when the read answers, and a reload counts from 0 again":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      clock.advance(2_000)
      check vm.notice == InboxLoadingNotice & " (2s)"
      source.answerRead(0)
      check vm.state.val == asReady
      check vm.notice == ""
      clock.advance(3_000)
      check clock.scheduled.len == 0    # the count's timer ended with the read
      vm.load()                         # a reload: its own count, from 0
      check vm.state.val == asLoading
      check vm.notice == InboxLoadingNotice
      clock.advance(1_000)
      check vm.notice == InboxLoadingNotice & " (1s)"
      check vm.notice(clock.nowMs + 4_000) == InboxLoadingNotice & " (5s)"
      vm.dispose()
      disposeRoot()

  test "one installed fake times the inbox's loading line, its mark, and the page it makes":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    var beats: seq[int]
    var left = -1
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead, slItemDetail})
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      clock.advance(1_500)
      check vm.notice == InboxLoadingNotice & " (1s)"
      source.answerRead(0)
      check vm.readiness.completeAt("inbox") == 1_500
      clock.advance(500)
      check vm.next()
      let page = vm.page
      check not page.isNil
      clock.advance(250)
      check page.readiness.completeAt("inbox-item") == -1   # still out
      source.answerDetail(0)
      check page.readiness.completeAt("inbox-item") == 250  # since its load
      vm.setPagesVisible(true)
      beats.add page.heartbeats
      clock.advance(ViewingHeartbeatMs)
      beats.add page.heartbeats
      vm.dispose()
      check page.isDisposed
      clock.advance(2 * ViewingHeartbeatMs)
      beats.add page.heartbeats
      left = clock.scheduled.len
      disposeRoot()
    check beats == @[1, 2, 2]
    check left == 0

  test "the count's timer runs only while the load's read is out: not before load, not on a reread, not after a failure":
    # Under fake time a cancelled timer stays in `scheduled` until it is due
    # (`cancelTimer` only marks it), so each "nothing scheduled" below is
    # read after the fake has run past a second.
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      clock.advance(2_000)
      check vm.state.val == asIdle
      check clock.scheduled.len == 0    # never loaded: no count
      vm.load()
      clock.advance(1_500)
      check vm.notice == InboxLoadingNotice & " (1s)"
      vm.load()                         # a load while one is out: a count of its own
      check vm.notice == InboxLoadingNotice
      clock.advance(600)
      check vm.notice == InboxLoadingNotice   # 600 ms since the second load
      clock.advance(400)
      check vm.notice == InboxLoadingNotice & " (1s)"
      check source.heldInboxReads.len == 2
      source.answerRead(1)
      check vm.state.val == asReady
      clock.advance(1_000)
      check clock.scheduled.len == 0
      source.resync()                   # a reread: the inbox stays shown
      check source.heldInboxReads.len == 3
      check vm.state.val == asReady
      clock.advance(2_000)
      check clock.scheduled.len == 0
      check vm.notice == ""
      vm.dispose()
      let failingSource = threeItems(holding = {slInboxRead})
      let failing = newInboxVM(failingSource)
      failing.load()
      clock.advance(1_000)
      check failing.notice == InboxLoadingNotice & " (1s)"
      failingSource.heldInboxReads[0](failure[InboxRead]("GET /api/v1/inbox answered 503"))
      check failing.state.val == asError
      clock.advance(2_000)
      check clock.scheduled.len == 0
      check failing.notice == ""
      failing.dispose()
      disposeRoot()

suite "settled actions, through an effect":
  # The inbox notes the operator's own confirmed answers from an effect of
  # its own over the shared tracker's `settled`, with a cursor, made under
  # its root; the tracker keeps no list of its readers. The answers are held
  # (`neverAnswered`) and confirmed by the test, so a batch can hold an
  # answer, the inbox event it causes and other actions' answers together.

  test "the operator's own answer confirmed inside a batch moves the inbox on when the batch ends":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      source.script.setRule(oaDecidePermission, neverAnswered())
      check vm.page.choosePermission("allow_once")
      check vm.current.val.id == P
      batch proc() =
        source.script.settle(0, ok = true)
        discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
        # Nothing reacts inside the batch.
        check vm.current.val.id == P
        check vm.focusRequests.val == 0
      check vm.ids == @[Q, E, L, F]
      check vm.current.val.id == Q
      check vm.focusRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "an answer and a heartbeat confirmed in one batch: the answer is still seen":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      source.script.setRule(oaDecidePermission, neverAnswered())
      source.script.setRule(oaMarkViewing, neverAnswered())
      check vm.page.choosePermission("allow_once")
      check vm.tracker.submit(source, markViewing(sessionIdOf(1)))
      discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
      check vm.current.val.id == P      # the answer is not confirmed yet
      batch proc() =
        source.script.settle(0, ok = true)   # the answer
        source.script.settle(0, ok = true)   # then the heartbeat
      check vm.current.val.id == Q
      check vm.focusRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "a disposed inbox over a shared tracker moves nothing, and leaves the tracker's readers as they were":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let tracker = newActionTracker()
      let readers = tracker.settled.observers.len
      let vm = newInboxVM(source, tracker = tracker, showPages = true)
      check tracker.settled.observers.len == readers + 1
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      source.script.setRule(oaDecidePermission, neverAnswered())
      check vm.page.choosePermission("allow_once")
      let moves = vm.moveCount
      let tabs = vm.requests.val
      vm.dispose()
      check tracker.settled.observers.len == readers
      let late = tracker.settledCursor()
      source.script.settle(0, ok = true)
      discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
      # The tracker still records the answer; the inbox does nothing with it.
      let taken = late.take()
      check taken.len == 1
      check taken[0].status == astConfirmed
      check vm.current.val.id == P
      check vm.focusRequests.val == 0
      check vm.moveCount == moves
      check vm.requests.val == tabs
      disposeRoot()

  test "an effect with a cursor sees every move of a batch, in order, once, after it":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      source.script.setRule(oaSetPriority, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      let cursor = tracker.settledCursor()
      var seen: seq[(string, ActionStatus)]
      var runs = 0
      createEffect proc() =
        inc runs
        for entry in cursor.take(): seen.add (entry.target, entry.status)
      check runs == 1
      check seen.len == 0
      batch proc() =
        check tracker.submit(source, viewing)
        check tracker.submit(source, priority)
        source.script.settle(0, ok = true)        # the heartbeat, confirmed
        check tracker.submit(source, viewing)     # its target again
        source.script.settle(0, ok = false, reason = "busy")   # the priority
        check runs == 1
        check seen.len == 0
      check runs == 2
      check seen == @[(viewing.targetOf, astSubmitting),
                      (priority.targetOf, astSubmitting),
                      (viewing.targetOf, astConfirmed),
                      (viewing.targetOf, astSubmitting),
                      (priority.targetOf, astFailed)]
      check tracker.settled.val.number == 5
      check tracker.settled.val.entry.target == priority.targetOf
      # A cursor made after a move does not see it; forgetting moves nothing.
      let late = tracker.settledCursor()
      check late.take().len == 0
      tracker.forget(priority.targetOf)
      tracker.clearSettled()
      check runs == 2
      check late.take().len == 0
      # Outside a batch, each move runs the effect at once.
      source.script.settle(0, ok = true)
      check runs == 3
      check seen[^1] == (viewing.targetOf, astConfirmed)
      let last = late.take()
      check last.len == 1
      check last[0].target == viewing.targetOf
      check last[0].status == astConfirmed
      disposeRoot()

  test "the deprecated listen hears each move at once outside a batch, and a batch's after it, in order":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      var heard: seq[ActionStatus]
      let id = tracker.listen(proc(entry: TrackedAction) =
        check entry.target == viewing.targetOf
        heard.add entry.status)
      check heard.len == 0               # never on registering
      check tracker.submit(source, viewing)
      check heard == @[astSubmitting]
      source.script.settle(0, ok = true)
      check heard == @[astSubmitting, astConfirmed]
      batch proc() =
        check tracker.submit(source, viewing)
        source.script.settle(0, ok = false, reason = "gone")
        check heard.len == 2             # nothing inside the batch
      check heard == @[astSubmitting, astConfirmed, astSubmitting, astFailed]
      tracker.unlisten(id)
      tracker.unlisten(id)               # a second time: nothing
      tracker.unlisten(id + 1000)        # an id never given: nothing
      check tracker.submit(source, viewing)
      source.script.settle(0, ok = true)
      check heard.len == 4
      disposeRoot()

  test "a deprecated listener outlives the owner it was registered under, until unlisten":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      var heard = 0
      var id = 0
      createRoot proc(disposeInner: proc()) =
        id = tracker.listen(proc(entry: TrackedAction) = inc heard)
        disposeInner()
      check tracker.submit(source, viewing)
      check heard == 1
      tracker.unlisten(id)
      source.script.settle(0, ok = true)
      check heard == 1
      disposeRoot()

suite "settled actions: cursors, and effects that submit":
  # The tracker's cursors and the effects that take through them, over a
  # source that answers every action at once with a failure and keeps
  # nothing (`newFailingDataSource`), or one whose answers are held
  # (`neverAnswered`). Each `submit` to the failing source makes two moves:
  # sent, then failed.

  test "two cursors made at different moves each take what they have not taken":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let early = tracker.settledCursor()
      check tracker.submit(failing, viewing)
      let late = tracker.settledCursor()
      check late.take().len == 0
      check tracker.submit(failing, viewing)
      var statuses: seq[ActionStatus]
      for entry in early.take(): statuses.add entry.status
      check statuses == @[astSubmitting, astFailed, astSubmitting, astFailed]
      check late.take().len == 2
      check early.take().len == 0
      check late.take().len == 0
      check tracker.settled.val.number == 4
      disposeRoot()

  test "a second take in one run returns nothing, and a take outside an effect makes no reader":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let readers = tracker.settled.observers.len
      let outside = tracker.settledCursor()
      check outside.take().len == 0
      check tracker.settled.observers.len == readers
      let cursor = tracker.settledCursor()
      var runs: seq[(int, int)]
      createEffect proc() =
        let first = cursor.take()
        let second = cursor.take()
        runs.add (first.len, second.len)
      check runs == @[(0, 0)]
      check tracker.submit(failing, viewing)
      check runs == @[(0, 0), (1, 0), (1, 0)]
      check outside.take().len == 2
      disposeRoot()

  test "a move made by the effect that takes is taken on its next run, before the write returns":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      let cursor = tracker.settledCursor()
      var taken: seq[(string, ActionStatus)]
      var resent = false
      var runs = 0
      createEffect proc() =
        inc runs
        for entry in cursor.take():
          taken.add (entry.target, entry.status)
          if entry.status == astFailed and entry.target == viewing.targetOf and
              not resent:
            resent = true
            check tracker.submit(failing, priority)
      check tracker.submit(failing, viewing)
      check taken == @[(viewing.targetOf, astSubmitting),
                       (viewing.targetOf, astFailed),
                       (priority.targetOf, astSubmitting),
                       (priority.targetOf, astFailed)]
      check runs <= 5
      let settledRuns = runs
      check tracker.submit(failing, viewing)
      check taken.len == 6
      check runs <= settledRuns + 2
      disposeRoot()

  test "followSettled hands over each write's or batch's moves, never none, until its owner ends":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      let readers = tracker.settled.observers.len
      var calls: seq[seq[ActionStatus]]
      let elsewhere = createSignal(0)
      createRoot proc(disposeInner: proc()) =
        tracker.followSettled(proc(moves: seq[TrackedAction]) =
          discard elsewhere.val             # read untracked: no reader made
          var statuses: seq[ActionStatus]
          for entry in moves: statuses.add entry.status
          calls.add statuses)
        check calls.len == 0                # never on being made
        check tracker.submit(failing, viewing)
        check calls == @[@[astSubmitting], @[astFailed]]
        check elsewhere.observers.len == 0
        batch proc() =
          check tracker.submit(failing, viewing)
          check tracker.submit(failing, priority)
        check calls.len == 3
        check calls[2] == @[astSubmitting, astFailed, astSubmitting, astFailed]
        tracker.forget(viewing.targetOf)    # no move: no call
        check calls.len == 3
        disposeInner()
      check tracker.settled.observers.len == readers
      check tracker.submit(failing, viewing)
      check calls.len == 3
      disposeRoot()

  test "an effect that reads revision and takes runs once per move, the move in hand":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let cursor = tracker.settledCursor()
      var runs: seq[(int, int)]
      createEffect proc() =
        let revision = tracker.revision.val
        runs.add (revision, cursor.take().len)
      check runs == @[(0, 0)]
      check tracker.submit(source, viewing)
      check runs == @[(0, 0), (1, 1)]
      source.script.settle(0, ok = true)
      check runs == @[(0, 0), (1, 1), (2, 1)]
      disposeRoot()

  test "an effect that submits does not run again when actions move later":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      var runs = 0
      createEffect proc() =
        inc runs
        if runs == 1:
          check tracker.submit(failing, priority)
      check runs == 1
      check tracker.submit(source, viewing)
      check not tracker.submit(source, viewing)   # refused: still in flight
      source.script.settle(0, ok = true)
      tracker.forget(viewing.targetOf)
      check tracker.submit(failing, priority)
      tracker.clearSettled()
      check runs == 1
      disposeRoot()

  when not defined(js):
    # Whether a move was freed is read from the native allocator
    # (`getOccupiedMem`). On JavaScript the collector frees unreachable
    # objects at a time of its own choosing and the page cannot ask for a
    # collection, so the same claim is not observable there; it rests on
    # the same graph: a disposed effect drops its function (isonim's
    # `cleanNode`), and with it the cursor `followSettled` gave it alone.
    # The disposed inbox stays referenced to the end of the case, as a host
    # that keeps a disposed viewmodel would hold it: the cursor must not be
    # reachable from the viewmodel's own closures.
    test "taken moves are freed: an idle cursor holds the moves after it, a disposed inbox still held none":
      createRoot proc(disposeRoot: proc()) =
        let failing = newFailingDataSource("gone")
        let tracker = newActionTracker()
        let viewing = markViewing(sessionIdOf(1))
        proc grownBy(beats: int): int =
          let before = getOccupiedMem()
          for i in 0 ..< beats:
            doAssert tracker.submit(failing, viewing)
          getOccupiedMem() - before
        const beats = 2000
        discard grownBy(200)                 # the allocator's own warm-up
        # The control: a cursor nobody takes holds every move made after it.
        var idle = tracker.settledCursor()
        let held = grownBy(beats)
        check held >= beats * 2 * sizeof(TrackedAction)
        check idle.take().len == beats * 2
        idle = nil
        # Live readers take every move; a disposed inbox (still referenced)
        # and an ended listener have ended their cursors. None of them holds
        # a move.
        let live = newInboxVM(populated(), tracker = tracker)
        let gone = newInboxVM(populated(), tracker = tracker)
        gone.dispose()
        var heard = 0
        discard tracker.listen(proc(entry: TrackedAction) = inc heard)
        let ended = tracker.listen(proc(entry: TrackedAction) = discard)
        tracker.unlisten(ended)
        let after = grownBy(beats)
        checkpoint "grown with an idle cursor: " & $held & " bytes; with the readers above: " & $after
        check heard == beats * 2
        check after < held div 8
        check gone.moveCount == 0
        live.dispose()
        disposeRoot()

suite "the action tracker's states":
  # The tracker alone, over the scripted source with its answers held
  # (`neverAnswered`, then `script.settle`) and the failing source, which
  # answers every action at once with a failure. Each case reads the
  # tracker as a surface does: its state, and an effect over it.

  test "sentCount counts what reached a source; a refused press and no source send nothing":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      check tracker.sentCount == 0
      check tracker.submit(failing, priority)
      check tracker.submit(failing, priority)
      check tracker.sentCount == 2
      check tracker.submit(source, viewing)
      check tracker.sentCount == 3
      check not tracker.submit(source, viewing) # still submitting: refused
      check tracker.sentCount == 3
      check source.record.len == 1
      # With no source to send to, the press is refused and nothing is tracked.
      let other = setPriority(sessionIdOf(2), "low")
      check not tracker.submit(AgentHarborDataSource(nil), other)
      check tracker.sentCount == 3
      check tracker.statusOf(other.targetOf) == astIdle
      check tracker.submitting.len == 1
      disposeRoot()

  test "clearSettled forgets every settled action and keeps those still submitting":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      var seen: seq[ActionStatus]
      createEffect proc() =
        seen.add tracker.statusOf(priority.targetOf)
      check tracker.submit(failing, priority)
      check tracker.submit(source, viewing)
      check seen[^1] == astFailed
      tracker.clearSettled()
      # A reader of the forgotten action sees it idle again.
      check seen[^1] == astIdle
      check tracker.entryOf(priority.targetOf).reason == ""
      check tracker.statusOf(viewing.targetOf) == astSubmitting
      check not tracker.submit(source, viewing) # still in flight
      source.script.settle(0, ok = true)
      check tracker.statusOf(viewing.targetOf) == astConfirmed
      disposeRoot()

  test "forget forgets a settled action, never one still submitting":
    createRoot proc(disposeRoot: proc()) =
      let failing = newFailingDataSource("gone")
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      let priority = setPriority(sessionIdOf(1), "high")
      var seen: seq[ActionStatus]
      createEffect proc() =
        seen.add tracker.statusOf(priority.targetOf)
      check tracker.submit(failing, priority)
      check seen[^1] == astFailed
      tracker.forget(priority.targetOf)
      check seen[^1] == astIdle
      check tracker.entryOf(priority.targetOf).reason == ""
      check tracker.submit(source, viewing)
      tracker.forget(viewing.targetOf)
      check tracker.statusOf(viewing.targetOf) == astSubmitting
      check not tracker.submit(source, viewing)
      check source.record.len == 1
      disposeRoot()

  test "an effect over entryOf or submitting runs again as each action moves":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      source.script.setRule(oaMarkViewing, neverAnswered())
      let tracker = newActionTracker()
      let viewing = markViewing(sessionIdOf(1))
      var statuses: seq[ActionStatus]
      var inFlight: seq[int]
      createEffect proc() =
        statuses.add tracker.entryOf(viewing.targetOf).status
      createEffect proc() =
        inFlight.add tracker.submitting.len
      check tracker.submit(source, viewing)
      source.script.settle(0, ok = true)
      check statuses == @[astIdle, astSubmitting, astConfirmed]
      check inFlight == @[0, 1, 0]
      disposeRoot()

suite "rows, steps and their tabs":
  test "a row pressed asks for its session's tab and leaves the cursor; an unknown row asks nothing":
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(populated())
      vm.load()
      vm.open(InboxItemRef(id: E))
      check vm.requestedSession.val == sessionIdOf(2)
      check vm.requests.val == 1
      check vm.current.val.isNone
      check vm.moveCount == 0
      vm.open(InboxItemRef(id: "inbox-item-none"))
      check vm.requestedSession.val == sessionIdOf(2)
      check vm.requests.val == 1
      vm.dispose()
      disposeRoot()

  test "a step to an item that names no session asks for no tab":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      var orphan = source.inbox.items[0]
      orphan.id = "inbox-item-orphan"
      orphan.session.id = ""
      orphan.position = 1
      discard source.sendInbox(InboxEvent(kind: ieAdded, item: orphan))
      check vm.ids[0] == "inbox-item-orphan"
      check vm.next()
      check vm.current.val.id == "inbox-item-orphan"
      check vm.requests.val == 0
      check vm.requestedSession.val == ""
      vm.open(InboxItemRef(id: "inbox-item-orphan"))
      check vm.requests.val == 0
      vm.dispose()
      disposeRoot()

  test "a press that lands on an item this inbox has not listed yet asks for its session's tab":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      vm.load()
      # The item reaches the server's inbox; its event has not reached this
      # viewmodel yet.
      var early = source.inbox.items[2]
      early.id = "inbox-item-early"
      early.session.id = "session-early"
      source.inbox.items.insert(early, 0)
      # Another item changes, so the next press waits for the server.
      var updated = source.inbox.items[1]
      updated.explanation = "Still waiting."
      discard source.sendInbox(InboxEvent(kind: ieUpdated, item: updated))
      check "inbox-item-early" notin vm.ids
      check vm.next()
      check vm.current.val.id == "inbox-item-early"
      check vm.requestedSession.val == "session-early"
      check vm.requests.val == 1
      vm.dispose()
      disposeRoot()

  test "an item reached by a step on another device shows the explanation strip":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let first = newInboxVM(source)
      let second = newInboxVM(source)
      first.load()
      second.load()
      check first.next()
      check second.current.val.id == P
      check second.explanationStrip.startsWith("1 of 5 \xC2\xB7 ")
      check second.explanationStrip == first.explanationStrip
      first.dispose()
      second.dispose()
      disposeRoot()

  test "while a reload's read is out, Next and Prev are disabled and post nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.canNext and vm.canPrev
      vm.load()
      check vm.state.val == asLoading
      check not vm.canNext
      check not vm.canPrev
      check not vm.next()
      check not vm.prev()
      check vm.moveCount == 0
      check vm.current.val.isNone
      source.answerRead(1)
      check vm.canNext and vm.canPrev
      vm.dispose()
      disposeRoot()

  test "an event before the inbox is read changes nothing":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source)
      let arriving = source.inbox.items[0]
      check not vm.applyEvent(InboxEvent(kind: ieAdded, item: arriving))
      check vm.count == 0
      vm.load()
      check vm.ids == @[P, Q, E, L, F]
      vm.dispose()
      disposeRoot()

  test "an inbox not loaded yet, or loading, is not empty":
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(newPendingDataSource())
      check not vm.isEmpty
      vm.load()
      check vm.state.val == asLoading
      check not vm.isEmpty
      check vm.notice == InboxLoadingNotice
      vm.dispose()
      disposeRoot()

suite "auto-switch: the receipt and the inbox event apart":
  test "a receipt that comes before its item leaves moves the inbox on only when the item leaves":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      source.script.setRule(oaDecidePermission, neverAnswered())
      check vm.page.choosePermission("allow_once")
      source.script.settle(0, ok = true) # confirmed; the item is still listed
      check vm.current.val.id == P
      check vm.focusRequests.val == 0
      discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
      check vm.current.val.id == Q
      check vm.focusRequests.val == 1
      vm.dispose()
      disposeRoot()

  test "an answer confirmed while its item is listed is dropped once the screen leaves the item":
    createRoot proc(disposeRoot: proc()) =
      let source = populated()
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      vm.setAutoSwitch(true)
      check vm.next()
      check vm.current.val.id == P
      source.script.setRule(oaDecidePermission, neverAnswered())
      check vm.page.choosePermission("allow_once")
      source.script.settle(0, ok = true)
      # The operator moves on and comes back before the item leaves.
      check vm.next()
      check vm.current.val.id == Q
      check vm.prev()
      check vm.current.val.id == P
      discard source.sendInbox(resolvedEvent(P, [Q, E, L, F]))
      check vm.current.val.id == P
      check vm.focusRequests.val == 0
      vm.dispose()
      disposeRoot()

suite "rereads after notices and refused posts":
  test "a notice that items left or were claimed, or that names no cursor, reads the inbox again":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.heldAhead.known
      var reads = source.heldInboxReads.len
      # Each change also tells another cursor's move, which alone reads
      # nothing (below): the change is what asks for the read.
      let triage = @[CursorNotice(name: "triage")]
      for notice in [InboxNotice(kind: inChanged, left: @[InboxItemRef(id: P)],
                                 cursors: triage),
                     InboxNotice(kind: inChanged, claims: @[InboxItemRef(id: Q)],
                                 cursors: triage),
                     InboxNotice(kind: inChanged)]:
        check vm.applyNotice(notice)
        inc reads
        check source.heldInboxReads.len == reads
        check not vm.heldAhead.known
        source.answerRead(reads - 1)
        check vm.heldAhead.known
      # A notice that only moves another cursor reads nothing.
      check not vm.applyNotice(InboxNotice(kind: inChanged, cursors: triage))
      check source.heldInboxReads.len == reads
      vm.dispose()
      disposeRoot()

  test "a refused post reads the cursor again, and the next answered post clears the error":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost, slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.next()
      source.heldCursorPosts.fail(0, "POST /api/v1/inbox/cursors/default answered 503")
      check "503" in vm.cursorError.val
      check source.heldInboxReads.len == 2
      check vm.state.val == asReady
      source.answerRead(1)
      check vm.next()
      source.heldCursorPosts.release(1)
      check vm.cursorError.val == ""
      vm.dispose()
      disposeRoot()

  test "a post refused while a reload's read is out leaves that read the load's":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slCursorPost, slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      check vm.next()
      vm.load()
      check vm.state.val == asLoading
      source.heldCursorPosts.fail(0, "POST /api/v1/inbox/cursors/default answered 503")
      check vm.state.val == asLoading
      check source.heldInboxReads.len == 2
      source.answerRead(1)
      check vm.state.val == asReady
      vm.dispose()
      disposeRoot()

  test "a failed reread keeps the inbox shown: no load error, the reason in cursorError":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source)
      vm.load()
      source.answerRead(0)
      source.resync()
      check source.heldInboxReads.len == 2
      source.heldInboxReads.fail(1, "GET /api/v1/inbox answered 502")
      check vm.state.val == asReady
      check vm.error.val == ""
      check "502" in vm.cursorError.val
      check vm.count == 3
      vm.dispose()
      disposeRoot()

  test "a reset closes the item page until an item is on screen again":
    createRoot proc(disposeRoot: proc()) =
      let source = threeItems(holding = {slInboxRead})
      let vm = newInboxVM(source, showPages = true)
      vm.load()
      source.answerRead(0)
      check vm.next()
      let old = vm.page
      check not old.isNil
      let reset = StreamReset(reason: "test")
      discard source.resetSubscribers.broadcast(success(reset))
      check vm.state.val == asLoading
      check vm.page.isNil
      check old.isDisposed
      source.answerRead(1)
      check vm.current.val.id == P
      check not vm.page.isNil
      check vm.page != old
      vm.dispose()
      disposeRoot()
