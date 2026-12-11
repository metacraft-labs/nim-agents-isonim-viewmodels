## `NodeHarborFollower`'s inbox (CTF-M7) on Node, and windows'
## `HostFedDataSource`s fed with what it posts: the operator's inbox in a
## desktop app (manager decision D92: the main process follows the server and
## forwards to each window). A read is answered by its id; presses go out one
## at a time, in the order asked; the inbox stream's frames are posted as
## sent; a server without the stream is said once. Two windows on the one
## follower stay on one walk: a step taken in window A is followed by window
## B's `InboxVM`. A write carries its request id as `Idempotency-Key`; one
## whose answer never comes is unconfirmed once the follower's timeout
## passes, and so is one answered with a 5xx, never refused; a 4xx is a
## refusal, and so is a write whose connection is refused, which never left.
##
## Test doubles, and why each is justified:
##
## - `support/fake_inbox_server` is a fake Agent Harbor server. No Agent
##   Harbor build serves the inbox stream or the cursor routes yet (`ah`
##   0.6.17 answers both 404), so nothing real can answer a press; the module
##   header says what it serves. These cases move to a real server when one
##   serves the routes. The writes' cases use the fake's stop, which keeps
##   the `Idempotency-Key` each write came with, can hold its answer back,
##   and answers with the status and body a case sets.
## - The windows' host here is this test: it hands each message the follower
##   posts to the windows as the desktop app's hub does (stream messages to
##   every window, a read's or a press's answer to the window that asked,
##   under that window's own id), through the text IPC carries
##   (`encodeHostMessage` / `decodeHostMessage`). The hub's own rules are
##   CodeTracer's and tested there.
##
## The follower runs as `tests/probes/node_follower_probe.nim` on Node
## (`support/node_probe`): a real `fetch` against the fake. When no `node` is
## available every case is skipped with the reason printed.
##
## Checks sit outside the reactive roots: a `check` inside a closure records
## its failure in a global and the case still reports OK. Native (the test);
## the follower under test is JavaScript.

import std/[json, monotimes, os, sequtils, strutils, tables, times, unittest]
import isonim/core/[owner, signals]
import nim_agents/agent_harbor/inbox_cursor
from nim_agent_harbor/testing/real_server import freePort
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source
import ./support/[fake_inbox_server, node_probe]

probeJs = if nodeExe.len > 0: compileProbe() else: ""

template needsNode(body: untyped) =
  if nodeExe.len == 0:
    echo "SKIPPED: no `node` on PATH to run the follower"
    skip()
  else:
    check probeJs.len > 0   # the probe compiled
    if probeJs.len > 0:
      body

proc inboxOf(messages: seq[HostMessage]; kind: HostMessageKind): seq[HostMessage] =
  messages.filterIt(it.kind == kind)

# ---------------------------------------------------------------------------
# Windows on one follower, as the desktop app's hub routes them
# ---------------------------------------------------------------------------

type Windows = ref object
  probe: Probe
  sources: seq[HostFedDataSource]
  owner: Table[int, (int, int)]   ## follower id -> (window, the window's id)
  nextId: int
  delivered: int                  ## messages already handed on

proc requestsFor(w: Windows; window: int): InboxRequests =
  let hub = w
  proc mapped(own: int): int =
    inc hub.nextId
    hub.owner[hub.nextId] = (window, own)
    hub.nextId
  proc read(id: int; cursor: string) =
    hub.probe.command("inbox-read " & $mapped(id) & " " & cursor)
  proc post(id: int; cursor: string; post: CursorPost) =
    hub.probe.command("inbox-post " & $mapped(id) & " " & cursor & " " &
      (if post.direction == pdNext: "next" else: "prev") & " " &
      $post.expectedVersion & " " & (if post.landedOn.len > 0: post.landedOn else: "-"))
  proc follow() = hub.probe.command("inbox-follow")
  InboxRequests(read: read, post: post, follow: follow)

proc pump(w: Windows) =
  ## Hands every message posted since the last call to the windows: stream
  ## messages to all, an answer to the window that asked, under its own id.
  let all = w.probe.messages
  for i in w.delivered ..< all.len:
    var m = decodeHostMessage(encodeHostMessage(all[i]))
    if m.kind in {hmInboxRead, hmCursorAnswer}:
      if m.loadId in w.owner:
        let (window, own) = w.owner[m.loadId]
        m.loadId = own
        discard w.sources[window].deliver(m)
    elif m.kind != hmFleet:
      for s in w.sources: discard s.deliver(m)
  w.delivered = all.len

proc pumpUntil(w: Windows; done: proc(): bool; seconds = 15): bool =
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    w.pump()
    if done(): return true
    sleep(20)
  false

# ---------------------------------------------------------------------------

suite "NodeHarborFollower: the inbox (fake server)":
  test "a read with the cursor is answered by its id":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      probe.command("inbox-read 5 default")
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmInboxRead).len > 0, seconds = 15)
      let reads = probe.messages.inboxOf(hmInboxRead)
      check reads.len == 1
      check reads[0].loadId == 5
      check reads[0].ok
      let read = inboxReadResult(reads[0].ok, reads[0].text)
      check read.ok
      check read.value.snapshot.items.len == Ids.len
      check read.value.cursor.known

  test "presses go out one at a time, in the order asked, each answered by its id":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      holdPosts.store(true)
      probe.command("inbox-post 1 default next 0 item-a")
      probe.command("inbox-post 2 default next 1 item-b")
      probe.command("inbox-post 3 default prev 2 -")
      sleep(500)
      let inFlightWhileHeld = posted().len
      holdPosts.store(false)
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmCursorAnswer).len == 3, seconds = 15)
      let answers = probe.messages.inboxOf(hmCursorAnswer)
      let bodies = posted()
      check inFlightWhileHeld == 1
      check answers.mapIt(it.loadId) == @[1, 2, 3]
      check answers.allIt(it.ok)
      check bodies.len == 3
      check bodies[0]["landedOn"].getStr == "item-a"
      check bodies[1]["landedOn"].getStr == "item-b"
      check not bodies[2].hasKey("landedOn")

  test "the inbox stream's frames are posted as sent, on the inbox stream":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      probe.command("inbox-follow")
      probe.command("inbox-follow")   # a second call opens nothing more
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.anyIt(it.kind == hmFrame and it.stream == hsInbox and it.event == "resync"))
      probe.command("inbox-post 1 default next 0 item-a")
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.anyIt(it.kind == hmFrame and it.stream == hsInbox and it.event == "changed"))
      let got = probe.messages
      let connecting = got.filterIt(it.kind == hmConnecting and it.stream == hsInbox)
      let changed = got.filterIt(it.kind == hmFrame and it.event == "changed")
      check connecting.len == 1
      check changed.len >= 1
      check "cursor" in changed[0].data

  test "a server without the inbox stream is said once, and not asked again":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      serveStream.store(false)
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      probe.command("inbox-follow")
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.anyIt(it.kind == hmStreamGone))
      sleep(1_000)   # longer than the follower's reconnect backoff
      let got = probe.messages
      check got.filterIt(it.kind == hmStreamGone).len == 1
      check got.filterIt(it.kind == hmConnecting and it.stream == hsInbox).len == 1
      check "404" in got.filterIt(it.kind == hmStreamGone)[0].text

suite "NodeHarborFollower: an action's request id (fake server)":
  test "a write carries its request id as Idempotency-Key; no answer in time is unconfirmed":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000,
                                  actionTimeoutMs = 500)
      defer: probe.stop()
      const key = "6f1c2d3e-0000-4000-8000-00000000000a"
      let stop = HostActionRequest(id: 1, httpMethod: "POST",
        path: "/api/v1/sessions/s-item-a/stop", what: "stop-session",
        idempotencyKey: key)
      probe.command("action " & encodeActionRequest(stop))
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmActionAnswer).len >= 1, seconds = 15)
      var answers = probe.messages.inboxOf(hmActionAnswer)
      check answers[0].loadId == 1
      check answers[0].ok and not answers[0].unconfirmed
      check actionKeysSeen() == @[key]
      # The server takes the stop and never answers: past the follower's
      # timeout it is unconfirmed, not refused. Sent again, the same key.
      holdActions.store(true)
      var again = stop
      again.id = 2
      probe.command("action " & encodeActionRequest(again))
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmActionAnswer).len >= 2, seconds = 15)
      answers = probe.messages.inboxOf(hmActionAnswer)
      check answers[1].loadId == 2
      check not answers[1].ok and not answers[1].missing
      check answers[1].unconfirmed
      check answers[1].text == "the stop-session was not answered: no answer within 1 s"
      check actionKeysSeen() == @[key, key]
      # A write with no request id carries no header.
      holdActions.store(false)
      var bare = stop
      bare.id = 3
      bare.idempotencyKey = ""
      probe.command("action " & encodeActionRequest(bare))
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmActionAnswer).len >= 3, seconds = 15)
      check actionKeysSeen() == @[key, key, ""]

  test "a 5xx answer to a write is not confirmed, never refused; a 4xx is refused":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      const key = "6f1c2d3e-0000-4000-8000-00000000000b"
      # A 5xx says nothing of whether Agent Harbor applied the stop (a
      # gateway's 504 may come after the server took it); a 409 refuses it.
      let replies = [
        (503, """{"status":503,"title":"Service Unavailable",""" &
              """"detail":"the executor did not answer"}""", "application/problem+json"),
        (504, "upstream timed out", "text/plain"),
        (409, """{"reason":"session_not_running",""" &
              """"message":"the session is not running"}""", "application/json")]
      for i, reply in replies:
        answerStops(reply[0], reply[1], reply[2])
        probe.command("action " & encodeActionRequest(HostActionRequest(id: i + 1,
          httpMethod: "POST", path: "/api/v1/sessions/s-item-a/stop",
          what: "stop-session", idempotencyKey: key)))
        let want = i + 1
        check probe.waitFor(proc(m: seq[HostMessage]): bool =
          m.inboxOf(hmActionAnswer).len >= want, seconds = 15)
      let answers = probe.messages.inboxOf(hmActionAnswer)
      check answers.len == 3
      if answers.len == 3:
        check answers[0].loadId == 1
        check not answers[0].ok and not answers[0].missing
        check answers[0].unconfirmed
        check answers[0].text ==
          "Agent Harbor answered the stop-session with HTTP 503: the executor did not answer"
        check not answers[1].ok and answers[1].unconfirmed
        check answers[1].text ==
          "Agent Harbor answered the stop-session with HTTP 504: upstream timed out"
        check not answers[2].ok and not answers[2].unconfirmed
        check answers[2].text == "Agent Harbor refused the stop-session " &
          "(HTTP 409, session_not_running): the session is not running"
      check actionKeysSeen() == @[key, key, key]

  test "a write whose connection is refused never left: refused, never unconfirmed":
    needsNode:
      # Nothing listens at the address: the request never leaves, so Agent
      # Harbor cannot have applied it, and a fresh press may send it anew.
      let probe = startProbePiped("http://127.0.0.1:" & $freePort().int, "",
                                  readTimeoutMs = 2_000)
      defer: probe.stop()
      probe.command("action " & encodeActionRequest(HostActionRequest(id: 1,
        httpMethod: "POST", path: "/api/v1/sessions/s-item-a/stop",
        what: "stop-session", idempotencyKey: "6f1c2d3e-0000-4000-8000-00000000000e")))
      check probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.inboxOf(hmActionAnswer).len >= 1, seconds = 15)
      let answers = probe.messages.inboxOf(hmActionAnswer)
      check answers.len == 1
      if answers.len == 1:
        check answers[0].loadId == 1
        check not answers[0].ok and not answers[0].missing
        check not answers[0].unconfirmed
        check answers[0].text.startsWith(
          "the stop-session was not sent: connect ECONNREFUSED 127.0.0.1:")

suite "two windows on one follower stay on one walk":
  test "a step taken in window A is followed by window B's InboxVM":
    needsNode:
      let fake = startFake()
      defer: fake.stop()
      let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000)
      defer: probe.stop()
      let w = Windows(probe: probe)
      let noFleet: FleetRequest = proc(loadId, pageSize: int) = discard
      w.sources.add newHostFedDataSource(noFleet, inbox = w.requestsFor(0))
      w.sources.add newHostFedDataSource(noFleet, inbox = w.requestsFor(1))
      var ready, steppedA, followedB = false
      var bShown, bTab = ""
      createRoot proc(disposeRoot: proc()) =
        let a = newInboxVM(w.sources[0])
        let b = newInboxVM(w.sources[1])
        a.load()
        b.load()
        # Both loaded, and both streams' resyncs read again: B can follow A's
        # step only through the stream's notice.
        ready = w.pumpUntil(proc(): bool =
          a.state.val == asReady and b.state.val == asReady and
            a.heldAhead.known and b.heldAhead.known and
            w.sources[0].connected(hsInbox) and readsAnswered() >= 4)
        steppedA = a.next()
        followedB = w.pumpUntil(proc(): bool = b.current.val.id == "item-a")
        bShown = b.current.val.id
        bTab = b.requestedSession.val
        a.dispose()
        b.dispose()
        disposeRoot()
      check ready
      check steppedA
      check followedB
      check bShown == "item-a"
      check bTab == "s-item-a"
