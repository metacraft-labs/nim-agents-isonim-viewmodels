## `LiveDataSource`'s inbox and its cursor, and `InboxVM` over it: a press
## switches before the server answers, the posts go out in the order pressed,
## a second front-end on the same cursor follows a step made in the first,
## and a server without the inbox stream says so once. A write carries its
## request id as `Idempotency-Key`; a 5xx answer, or none within the
## transport's deadline, is not confirmed, and a 4xx is refused, as is a
## write whose connection is refused, which never left.
##
## Test doubles, and why each is justified:
##
## - `FakeHarbor` serves `GET /api/v1/inbox?cursor=`, `GET /api/v1/inbox/events`
##   and `POST /api/v1/inbox/cursors/{name}/next|prev` in the REST contract's
##   shapes, keeping the cursor by nim-agents' rules (`walkNext`, `walkPrev`,
##   `aheadOf`). No Agent Harbor build serves the inbox stream or the cursor
##   routes yet (`ah` 0.6.17 answers both 404), so nothing real can answer a
##   press; it holds a post back on request, the only way to show a press
##   that does not wait for its answer. Its cursor and `ahead` shapes are the
##   published contract's (`InboxCursorPosition`, `InboxCursorAhead`). The
##   writes' cases use its session stop, which keeps the `Idempotency-Key`
##   each came with and answers as the case sets (a 503, a refusal) or holds
##   the answer back: no server reports the key or answers so on request.
##   These cases move to a real server when one serves the routes.
## - The last case runs against a real `ah server` (nim-agent-harbor's
##   `testing/real_server`): it is skipped, with the reason printed, when no
##   `ah` binary is available. What it checks depends on what that build
##   serves, which the case asks the server first (`serverServes`), because
##   the version an `ah` binary reports does not say: builds that all report
##   `0.6.16-dev` differ on whether they serve `GET /api/v1/inbox`, and builds
##   that all report `0.6.17-dev` differ on whether they serve its stream
##   (measured 2026-11-29 over every 0.6.16 and 0.6.17 build on two hosts).
##   A build without the inbox fails the case, saying so; with the inbox and
##   not its stream, the missing stream must be said once; with both, the
##   source must follow the stream and never say it is missing.
##
## The test is the host: it calls `pump()`, as a UI loop does. Checks sit
## outside the reactive roots, as in `test_live_source.nim`. Native only.

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks, monotimes,
            osproc,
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

suite "LiveDataSource: a write's request id and its answer (fake server)":
  test "a write carries its request id as Idempotency-Key; a 5xx answer is not confirmed, a 4xx refused":
    let fake = startFake()
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: source.close()
    const key = "6f1c2d3e-0000-4000-8000-00000000000c"
    var answers: seq[DataResult[ActionReceipt]]
    let collect = proc(answer: DataResult[ActionReceipt]) = answers.add answer
    # Answered; then a 503, which says nothing of whether Agent Harbor
    # applied the stop; then a refusal.
    let replies = [
      (0, "", ""),
      (503, """{"status":503,"detail":"the executor did not answer"}""",
       "application/problem+json"),
      (409, """{"reason":"session_not_running",""" &
            """"message":"the session is not running"}""", "application/json")]
    var answered: seq[bool]
    for i, reply in replies:
      answerStops(reply[0], reply[1], reply[2])
      source.submitAction(stopSession("s-item-a"), collect, key)
      let want = i + 1
      answered.add [source].pumpUntil(proc(): bool = answers.len >= want)
    check answered == @[true, true, true]
    check answers.len == 3
    if answers.len == 3:
      check answers[0].ok
      check not answers[1].ok and not answers[1].missing
      check answers[1].unconfirmed
      check answers[1].error ==
        "Agent Harbor answered the stop-session with HTTP 503: the executor did not answer"
      check not answers[2].ok and not answers[2].unconfirmed
      check answers[2].error == "Agent Harbor refused the stop-session " &
        "(HTTP 409, session_not_running): the session is not running"
    check actionKeysSeen() == @[key, key, key]

  test "a write whose answer never comes is not confirmed once the transport's deadline passes":
    # The native transport's control deadline is 30 s (nim-agent-harbor's
    # `nativeHarborTransport`), and the source has no other: this case waits
    # it out.
    let fake = startFake()
    defer: fake.stop()
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    defer: source.close()
    const key = "6f1c2d3e-0000-4000-8000-00000000000d"
    var answers: seq[DataResult[ActionReceipt]]
    let collect = proc(answer: DataResult[ActionReceipt]) = answers.add answer
    holdActions.store(true)
    source.submitAction(stopSession("s-item-a"), collect, key)
    let answered = [source].pumpUntil(proc(): bool = answers.len >= 1,
                                      timeoutMs = 45_000)
    holdActions.store(false)
    check answered
    check answers.len == 1
    if answers.len == 1:
      check not answers[0].ok and not answers[0].missing
      check answers[0].unconfirmed
      # The reason's first line: a debug build's async code appends its
      # traceback to the transport's message.
      check answers[0].error.splitLines()[0] ==
        "the stop-session was not answered: Harbor control request deadline exceeded"
    check actionKeysSeen() == @[key]

  test "a write whose connection is refused never left: refused, never unconfirmed":
    # Nothing listens at the address: the request never leaves, so Agent
    # Harbor cannot have applied it, and a fresh press may send it anew.
    let source = newLiveDataSource("http://127.0.0.1:" & $freePort().int,
                                   readTimeoutMs = 2_000)
    defer: source.close()
    var answers: seq[DataResult[ActionReceipt]]
    let collect = proc(answer: DataResult[ActionReceipt]) = answers.add answer
    source.submitAction(stopSession("s-item-a"), collect,
                        "6f1c2d3e-0000-4000-8000-00000000000f")
    check [source].pumpUntil(proc(): bool = answers.len >= 1)
    check answers.len == 1
    if answers.len == 1:
      check not answers[0].ok and not answers[0].missing
      check not answers[0].unconfirmed
      check answers[0].error == "the stop-session was not sent: Connection refused"

let binary = serverBinary()

proc statusOf(baseUrl, path, apiKey: string): int =
  ## The HTTP status `GET <path>` answers, read from the status line alone so
  ## that a stream, which never ends its body, answers too; 0 when nothing
  ## answers within two seconds.
  let hostPort = baseUrl.split("://")[1]
  let host = hostPort.split(':')[0]
  let port = Port(parseInt(hostPort.split(':')[1]))
  var socket = newSocket()
  defer: socket.close()
  try:
    socket.connect(host, port, timeout = 2_000)
    socket.send("GET " & path & " HTTP/1.1\r\nHost: " & hostPort &
      "\r\nAuthorization: ApiKey " & apiKey & "\r\nConnection: close\r\n\r\n")
    let line = socket.recvLine(timeout = 2_000)   # "HTTP/1.1 200 OK"
    let parts = line.split(' ')
    if parts.len >= 2: result = parseInt(parts[1])
  except CatchableError:
    result = 0

type ServerServes = object
  inbox: int    ## `GET /api/v1/inbox?cursor=default`
  stream: int   ## `GET /api/v1/inbox/events`

proc serverServes(baseUrl, apiKey: string): ServerServes =
  ServerServes(inbox: statusOf(baseUrl, "/api/v1/inbox?cursor=default", apiKey),
               stream: statusOf(baseUrl, "/api/v1/inbox/events", apiKey))

proc versionOf(binary: string): string =
  try: execProcess(binary, args = ["--version"], options = {poUsePath}).strip
  except CatchableError: "(no --version)"

suite "LiveDataSource: the inbox on a real server":
  test "the read answers with no cursor; the stream is followed if served, else said gone once":
    if binary.len == 0:
      echo "SKIPPED: no Agent Harbor server binary: `ah` is not on PATH and " &
        "AH_SERVER_BIN is unset"
      skip()
    else:
      let server = startServer(binary, "test-key")
      defer: server.stop()
      let serves = serverServes(server.baseUrl, "test-key")
      let build = binary & " (" & versionOf(binary) & ")"
      echo "  server: ", build, ": GET /api/v1/inbox ", serves.inbox,
        ", GET /api/v1/inbox/events ", serves.stream
      if serves.inbox != 200:
        # Not this case's to excuse: the inbox is what it holds the source to.
        checkpoint "needs an Agent Harbor server that serves GET /api/v1/inbox; " &
          build & " answers " & $serves.inbox & ". Put such an `ah` on PATH or " &
          "name it in AH_SERVER_BIN (ah 0.6.17 release builds serve it; many " &
          "0.6.16 builds do not)."
        fail()
      else:
        let source = newLiveDataSource(server.baseUrl, apiKeyAuth("test-key"),
                                       readTimeoutMs = 2_000)
        defer: source.close()
        let streamServed = serves.stream == 200
        var state = asIdle
        var count = -1
        var gone = false
        var connectionsAfterGone = -1
        var followed = false
        var saidGone = false
        createRoot proc(disposeRoot: proc()) =
          let vm = newInboxVM(source)
          vm.load()
          discard [source].pumpUntil(proc(): bool = vm.state.val != asLoading)
          state = vm.state.val
          count = vm.count
          if streamServed:
            followed = [source].pumpUntil(proc(): bool = source.connected(skInbox))
            sleep(1_000)
            discard source.pump()
            saidGone = "does not serve the inbox stream" in source.lastError(skInbox)
          else:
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
        if streamServed:
          check followed            # the stream's frames reach the source
          check not saidGone        # and it is never said to be missing
        else:
          check gone
          check connectionsAfterGone == 0   # said once, never asked again
