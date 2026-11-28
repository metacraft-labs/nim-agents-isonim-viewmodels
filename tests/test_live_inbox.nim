## `LiveDataSource`'s inbox and its cursor, and `InboxVM` over it: a press
## switches before the server answers, the posts go out in the order pressed,
## a second front-end on the same cursor follows a step made in the first,
## and a server without the inbox stream says so once.
##
## Test doubles, and why each is justified:
##
## - `FakeHarbor` serves `GET /api/v1/inbox?cursor=`, `GET /api/v1/inbox/events`
##   and `POST /api/v1/inbox/cursors/{name}/next|prev` in the REST contract's
##   shapes, keeping the cursor by nim-agents' rules (`walkNext`, `walkPrev`,
##   `aheadOf`). No Agent Harbor build serves the inbox stream or the cursor
##   routes yet (`ah` 0.6.17 answers both 404), so nothing real can answer a
##   press; it holds a post back on request, the only way to show a press
##   that does not wait for its answer. Its cursor-block and `ahead` shapes are
##   the same guesses nim-agents' readers make, named there in test names.
##   These cases move to a real server when one serves the routes.
## - The last case runs against a real `ah server` (nim-agent-harbor's
##   `testing/real_server`), which serves the inbox and not its stream: it is
##   skipped, with the reason printed, when no `ah` binary is available.
##
## The test is the host: it calls `pump()`, as a UI loop does. Checks sit
## outside the reactive roots, as in `test_live_source.nim`. Native only.

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks, monotimes,
            net, os, strutils, times, unittest]
import isonim/core/[owner, signals]
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents/agent_harbor/[inbox, inbox_cursor]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import ./support/fake_inbox_server

# ---------------------------------------------------------------------------
# Pumping
# ---------------------------------------------------------------------------

proc pumpUntil(sources: openArray[LiveDataSource]; done: proc(): bool;
               timeoutMs = 10_000): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    for source in sources: discard source.pump()
    if done(): return true
    sleep(5)
  false

suite "LiveDataSource: the inbox and its cursor (fake server)":
  test "a press switches before the server answers, and the posts go out in the order pressed":
    let fake = startFake()
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: source.close()
    var loaded, resynced, firstShown, secondShown, pendingAfterFour, settled = false
    var afterAnswer = ""
    var inFlightHeld = -1
    createRoot proc(disposeRoot: proc()) =
      let vm = newInboxVM(source)
      vm.load()
      loaded = [source].pumpUntil(proc(): bool = vm.state.val == asReady)
      # The stream's first frame is a resync, which forgets the targets and
      # reads again (once the load has landed, if it comes first): press only
      # once that read is taken, or the first press waits for it, as it
      # should, and the case shows nothing.
      resynced = [source].pumpUntil(proc(): bool =
        source.connected(skInbox) and readsAnswered() >= 2 and
          vm.heldAhead.known and vm.heldAhead.next.len == 3)
      holdPosts.store(true)
      # Three presses switch at once, with every post held at the server.
      discard vm.next()
      firstShown = vm.current.val.id == "item-a"
      discard vm.next()
      secondShown = vm.current.val.id == "item-b"
      discard vm.next()
      discard vm.next()          # beyond the three targets the read held
      pendingAfterFour = vm.cursorPending.val and vm.current.val.id == "item-a"
      inFlightHeld = vm.inFlight
      holdPosts.store(false)
      settled = [source].pumpUntil(proc(): bool = vm.inFlight == 0)
      afterAnswer = vm.current.val.id
      vm.dispose()
      disposeRoot()
    check loaded
    check resynced
    check firstShown
    check secondShown
    check pendingAfterFour
    check inFlightHeld == 4
    check settled
    # From item-a the server's Next is the top excluding it: item-b.
    check afterAnswer == "item-b"
    let posts = posted()
    check posts.len == 4
    check posts[0]["landedOn"].getStr == "item-a"
    check posts[0]["expectedVersion"].getInt == 0
    check posts[1]["landedOn"].getStr == "item-b"
    check posts[2]["landedOn"].getStr == "item-a"
    check not posts[3].hasKey("landedOn")

  test "a second front-end on the same cursor follows a step made in the first, within one pump of the frame":
    let fake = startFake()
    defer: fake.stop()
    let deviceA = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    let deviceB = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: deviceA.close()
    defer: deviceB.close()
    var ready, streaming, followed, followedBack = false
    var bTab = ""
    createRoot proc(disposeRoot: proc()) =
      let a = newInboxVM(deviceA)
      let b = newInboxVM(deviceB)
      a.load()
      b.load()
      ready = [deviceA, deviceB].pumpUntil(proc(): bool =
        a.state.val == asReady and b.state.val == asReady)
      # Both streams' resyncs read again: step only once both reads are
      # taken, so B can follow A's step only through the stream's notice.
      streaming = [deviceA, deviceB].pumpUntil(proc(): bool =
        deviceA.connected(skInbox) and deviceB.connected(skInbox) and
          readsAnswered() >= 4 and a.heldAhead.known and b.heldAhead.known)
      discard a.next()
      followed = [deviceA, deviceB].pumpUntil(proc(): bool =
        b.current.val.id == "item-a")
      bTab = b.requestedSession.val
      discard b.prev()           # nothing visited before item-a: wraps to item-c
      followedBack = [deviceA, deviceB].pumpUntil(proc(): bool =
        a.current.val.id == "item-c")
      a.dispose()
      b.dispose()
      disposeRoot()
    check ready
    check streaming
    check followed
    check bTab == "s-item-a"
    check followedBack

  test "a closed source answers a read and a post with an error, and posts nothing":
    # The empty inbox's negative control (no press posts) is the viewmodel's,
    # in test_inbox_vm.
    let fake = startFake()
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    source.close()
    var readError, postError = ""
    source.loadInboxRead("default", proc(answer: DataResult[InboxRead]) =
      readError = answer.error)
    source.postInboxCursor("default", CursorPost(direction: pdNext),
      proc(answer: DataResult[CursorAnswer]) = postError = answer.error)
    check "closed" in readError
    check "closed" in postError
    sleep(50)
    check posted().len == 0

let binary = serverBinary()

suite "LiveDataSource: the inbox on a server without its stream (real server)":
  test "the read answers with no cursor, and the missing stream is said once":
    if binary.len == 0:
      echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
        "AH_SERVER_BIN is unset"
      skip()
    else:
      let server = startServer(binary, "test-key")
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth("test-key"),
                                     readTimeoutMs = 2_000)
      defer: source.close()
      var state = asIdle
      var count = -1
      var gone = false
      var connectionsAfterGone = -1
      createRoot proc(disposeRoot: proc()) =
        let vm = newInboxVM(source)
        vm.load()
        discard [source].pumpUntil(proc(): bool = vm.state.val != asLoading)
        state = vm.state.val
        count = vm.count
        gone = [source].pumpUntil(proc(): bool =
          "does not serve the inbox stream" in source.lastError(skInbox))
        # Counted from the moment the 404 is said, not from the start: on a
        # loaded host the first connection can fail another way (a read
        # timeout) and be retried before the server's 404 arrives, which is
        # the worker's ordinary backoff, not a second "gone".
        let atGone = source.connections(skInbox)
        sleep(1_000)   # four times the worker's 250 ms minimum backoff
        discard source.pump()
        connectionsAfterGone = source.connections(skInbox) - atGone
        vm.dispose()
        disposeRoot()
      check state == asReady
      check count == 0
      check gone
      check connectionsAfterGone == 0   # said once, never asked again
