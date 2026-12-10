## `HostFedDataSource`: the data source of a window whose host follows the
## Agent Harbor server for it (manager decision D92: in a desktop app the
## main process follows the server and forwards what it reads to each window
## over IPC). The window's source asks the host for the fleet and is handed
## the host's messages; the session strip and the fleet list read it as
## they read any source.
##
## No mocks: the host's half here is this test, posting the messages a host
## posts (`host_messages.nim`) with the repository's synthetic fleet
## (`fixtures/agent-harbor/fleet/`), and every message crosses the boundary
## as the text IPC carries (`encodeHostMessage` / `decodeHostMessage`). The
## host's own half, the Node follower against a real server, is
## `test_node_follower.nim`.
##
## Checks sit outside the reactive roots: a `check` inside a closure records
## its failure in a global and the case still reports OK, so each case
## collects what it saw and asserts afterwards. Native and JavaScript.

import std/[json, sequtils, strutils, unittest]
import isonim/core/owner
import isonim/services/readiness
import nim_everywhere/fake_time
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/[host_messages, host_fed_source]
import nim_agents/agent_harbor/operator_actions

const
  sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
  firstId = "c43bad2a-276d-40d4-a1e5-19fa40e9e482"
  newId = "0e5f00d1-0000-4000-8000-0000000000aa"
  sessionA = "5e551011-0000-4000-8000-0000000000a1"
  sessionB = "5e551011-0000-4000-8000-0000000000b2"

type Asked = ref object
  loads: seq[tuple[loadId, pageSize: int]]

proc asker(asked: Asked): FleetRequest =
  result = proc(loadId, pageSize: int) = asked.loads.add (loadId, pageSize)

proc viaIpc(message: HostMessage): HostMessage =
  ## The message as the window receives it: through the text IPC carries.
  decodeHostMessage(encodeHostMessage(message))

proc fleetAnswer(loadId: int; body = sessionsJson): HostMessage =
  let node = parseJson(body)
  HostMessage(kind: hmFleet, loadId: loadId, ok: true,
    text: $(%*{"items": node["items"], "total": node["items"].len}))

proc created(id, cursor: string): HostMessage =
  HostMessage(kind: hmFrame, stream: hsLifecycle, event: "lifecycle",
    id: cursor, data: $(%*{"kind": "session_created", "sessionId": id,
      "status": "queued", "agent": "claude", "at": "2026-01-15T10:00:00.000Z"}))

proc resync(cursor: string): HostMessage =
  HostMessage(kind: hmFrame, stream: hsLifecycle, event: "resync",
    data: $(%*{"cursor": cursor, "reason": "no_cursor"}))

type Seen = object
  state: AsyncState
  listed: seq[string]
  error: string

proc seen(vm: SessionTabStripVM): Seen =
  Seen(state: vm.state.val, listed: vm.listedSessions.mapIt(it.id),
    error: vm.error.val)

proc run(steps: proc(source: HostFedDataSource; vm: SessionTabStripVM;
                     log: var seq[Seen])): seq[Seen] =
  var log: seq[Seen]
  createRoot proc(disposeRoot: proc()) =
    let source = newHostFedDataSource(asker(Asked()), label = "host: test")
    let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
    steps(source, vm, log)
    vm.dispose()
    disposeRoot()
  log

suite "a window's source, fed by its host":
  test "loading asks the host, and the host's answer is the fleet":
    let asked = Asked()
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked), label = "host: test",
                                        fleetPageSize = 200)
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      log.add vm.seen
      check source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId)))
      log.add vm.seen
      vm.dispose()
      disposeRoot()
    check asked.loads.len == 1
    check asked.loads[0].pageSize == 200
    check log[0].state == asLoading
    check log[1].state == asReady
    check log[1].listed.len == 48
    check firstId in log[1].listed

  test "a refused listing is an error the strip says, never an empty fleet":
    let asked = Asked()
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard source.deliver(viaIpc(HostMessage(kind: hmFleet,
        loadId: asked.loads[0].loadId, ok: false,
        text: "Harbor session list failed (HTTP 401): unauthorized")))
      log.add vm.seen
      vm.dispose()
      disposeRoot()
    check log[0].state == asError
    check "401" in log[0].error
    check log[0].listed.len == 0

  test "an unreadable listing is an error too":
    let asked = Asked()
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard source.deliver(HostMessage(kind: hmFleet,
        loadId: asked.loads[0].loadId, ok: true, text: "not json"))
      log.add vm.seen
      vm.dispose()
      disposeRoot()
    check log[0].state == asError
    check log[0].error.len > 0

  test "a session created on the server joins the list from its frame":
    let asked = Asked()
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId)))
      discard source.deliver(viaIpc(created(newId, "e1-49")))
      log.add vm.seen
      check source.cursor == "e1-49"
      vm.dispose()
      disposeRoot()
    check newId in log[0].listed
    check log[0].listed.len == 49

  test "a resync is a reset: the strip loads again":
    let asked = Asked()
    var cursor = ""
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId)))
      discard source.deliver(viaIpc(resync("e2-0")))
      cursor = source.cursor
      vm.dispose()
      disposeRoot()
    check asked.loads.len == 2
    check asked.loads[1].loadId != asked.loads[0].loadId
    check cursor == "e2-0"

  test "the connection's state is the host's":
    var states: seq[(bool, string, int)]
    discard run(proc(source: HostFedDataSource; vm: SessionTabStripVM;
                     log: var seq[Seen]) =
      states.add (source.connected, source.lastError, source.connections)
      discard source.deliver(viaIpc(HostMessage(kind: hmConnecting)))
      discard source.deliver(viaIpc(HostMessage(kind: hmConnected)))
      states.add (source.connected, source.lastError, source.connections)
      discard source.deliver(viaIpc(HostMessage(kind: hmDisconnected,
        text: "the feed ended")))
      states.add (source.connected, source.lastError, source.connections))
    check states[0] == (false, "", 0)
    check states[1] == (true, "", 1)
    check states[2] == (false, "the feed ended", 1)

  test "an answer to a load the window did not ask for is ignored":
    let asked = Asked()
    var handled = true
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      handled = source.deliver(fleetAnswer(asked.loads[0].loadId + 100))
      log.add vm.seen
      vm.dispose()
      disposeRoot()
    check not handled
    check log[0].state == asLoading

  test "after close nothing is delivered and nothing is asked":
    let asked = Asked()
    var handled = true
    var log: seq[Seen]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      discard source.deliver(fleetAnswer(asked.loads[0].loadId))
      source.close()
      handled = source.deliver(created(newId, "e1-49"))
      log.add vm.seen
      var answered = ""
      source.loadFleet(proc(r: DataResult[FleetSnapshot]) =
        answered = if r.ok: "ok" else: r.error)
      log.add Seen(error: answered)
      vm.dispose()
      disposeRoot()
    check not handled
    check newId notin log[0].listed
    check asked.loads.len == 1
    check "closed" in log[1].error

  test "a listing for a replaced load or a disposed strip moves nothing":
    # The host answers each load when the test says, as a slow host would:
    # the answers of a load the strip replaced, and of one still out when
    # the strip was disposed, are delivered and change nothing.
    let asked = Asked()
    let firstOnly = block:
      let node = parseJson(sessionsJson)
      $(%*{"items": [node["items"][0]]})
    var log: seq[Seen]
    var delivered: seq[bool]
    var revisions: seq[int]
    var afterDispose: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      vm.load()
      log.add vm.seen                                             # 0
      delivered.add source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId,
                                                      firstOnly)))
      log.add vm.seen                                             # 1
      revisions.add vm.revision.val
      delivered.add source.deliver(viaIpc(fleetAnswer(asked.loads[1].loadId)))
      log.add vm.seen                                             # 2
      # A reload shows the wait and keeps the list shown; its refusal says
      # why and keeps it too.
      vm.load()
      log.add vm.seen                                             # 3
      delivered.add source.deliver(viaIpc(HostMessage(kind: hmFleet,
        loadId: asked.loads[2].loadId, ok: false, text: "refused (HTTP 503)")))
      log.add vm.seen                                             # 4
      vm.load()
      log.add vm.seen                                             # 5
      revisions.add vm.revision.val
      vm.dispose()
      delivered.add source.deliver(viaIpc(fleetAnswer(asked.loads[3].loadId,
                                                      firstOnly)))
      revisions.add vm.revision.val
      afterDispose = vm.listedSessions.mapIt(it.id)
      disposeRoot()
    check asked.loads.len == 4
    check delivered == @[true, true, true, true]
    check log[0].state == asLoading
    check log[1].state == asLoading
    check log[1].listed.len == 0
    check revisions[0] == 0
    check log[2].state == asReady and log[2].error == ""
    check log[2].listed.len == 48
    check log[3].state == asLoading and log[3].error == ""
    check log[3].listed.len == 48
    check log[4].state == asError and "503" in log[4].error
    check log[4].listed.len == 48
    check log[5].state == asLoading and log[5].error == ""
    check revisions[2] == revisions[1]
    check afterDispose.len == 48

  test "the strip's readiness marks, per load, on fake time":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let asked = Asked()
    var tabs: seq[int64]
    var groups: seq[bool]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked))
      let vm = newSessionTabStripVM(source, tabs = tsOpenedOnly)
      vm.load()
      clock.advance(25)
      tabs.add vm.readiness.completeAt("session-tabs")    # -1: not yet
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId)))
      tabs.add vm.readiness.firstAt("session-tabs")
      tabs.add vm.readiness.completeAt("session-tabs")
      # This source serves no initiatives: their load failed, unmarked.
      groups.add vm.readiness.has("session-tab-groups")
      vm.load()
      tabs.add vm.readiness.completeAt("session-tabs")    # -1: a new load
      clock.advance(10)
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[1].loadId)))
      tabs.add vm.readiness.completeAt("session-tabs")
      vm.dispose()
      disposeRoot()
    check tabs == @[-1'i64, 25, 25, -1, 10]
    check groups == @[false]

suite "the messages, as IPC carries them":
  test "every kind round-trips through its text":
    let messages = @[
      HostMessage(kind: hmConnecting, stream: hsLifecycle),
      HostMessage(kind: hmConnected, stream: hsLifecycle),
      HostMessage(kind: hmDisconnected, stream: hsLifecycle, text: "stalled"),
      created(newId, "e1-7"),
      HostMessage(kind: hmFleet, loadId: 3, ok: false, text: "refused"),
      fleetAnswer(4),
      HostMessage(kind: hmConnecting, stream: hsSession, session: sessionA, follow: 2),
      HostMessage(kind: hmDisconnected, stream: hsSession, session: sessionA,
                  follow: 2, text: "the session's stream ended"),
      HostMessage(kind: hmFrame, stream: hsSession, session: sessionA, follow: 2,
                  event: "session", data: "{\"type\":\"status\"}", id: "4"),
      HostMessage(kind: hmSessionCount, stream: hsSession, session: sessionA,
                  follow: 2, ok: true, text: "3"),
      HostMessage(kind: hmSessionCount, stream: hsSession, session: sessionA,
                  follow: 2, missing: true, text: "(HTTP 404)"),
      HostMessage(kind: hmSessionAgain, stream: hsSession, session: sessionA,
                  follow: 2, text: "5"),
      HostMessage(kind: hmSessionDone, stream: hsSession, session: sessionA,
                  follow: 2, text: "completed")]
    for message in messages:
      check viaIpc(message) == message

  test "a text that is not a message is refused, naming why":
    for text in ["", "not json", "[]", """{"kind": "nonsense"}""",
                 """{"kind": "fleet", "loadId": "x"}""",
                 """{"kind": "session-count", "stream": "session", "follow": 1, "ok": true}""",
                 """{"kind": "frame", "stream": "session", "session": "s", "data": "{}"}""",
                 """{"kind": "session-count", "stream": "session", "session": "s", "follow": 1}"""]:
      var refused = false
      try:
        discard decodeHostMessage(text)
      except ValueError as error:
        refused = error.msg.len > 0
      check refused

# ---------------------------------------------------------------------------
# The inbox (CTF-M7)
# ---------------------------------------------------------------------------

const
  inboxBody = """{"items": [], "generatedAt": "2026-11-28T08:05:00Z",
    "cursor": {"name": "default", "itemId": null, "visitedDepth": 0,
               "cursorVersion": 0,
               "ahead": {"next": [], "prev": [], "basedOn": 0}}}"""
  answerBody = """{"item": null, "visitedDepth": 0, "cursorVersion": 1,
    "ahead": {"next": [], "prev": [], "basedOn": 1}}"""

type InboxAsked = ref object
  reads: seq[tuple[id: int, cursor: string]]
  posts: seq[tuple[id: int, cursor: string, post: CursorPost]]
  follows: int

proc inboxAsker(asked: InboxAsked): InboxRequests =
  proc read(id: int; cursor: string) = asked.reads.add (id, cursor)
  proc post(id: int; cursor: string; post: CursorPost) =
    asked.posts.add (id, cursor, post)
  proc follow() = inc asked.follows
  InboxRequests(read: read, post: post, follow: follow)

proc inboxFrame(event, data, id: string): HostMessage =
  HostMessage(kind: hmFrame, stream: hsInbox, event: event, data: data, id: id)

suite "a window's inbox, fed by its host":
  test "a read asks the host and is answered by its id; an unknown id is not":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker, inbox = asked.inboxAsker)
    var answered: seq[DataResult[InboxRead]]
    source.loadInboxRead("default", proc(a: DataResult[InboxRead]) = answered.add a)
    let other = source.deliver(viaIpc(HostMessage(kind: hmInboxRead,
      loadId: asked.reads[0].id + 100, ok: true, text: inboxBody)))
    let mine = source.deliver(viaIpc(HostMessage(kind: hmInboxRead,
      loadId: asked.reads[0].id, ok: true, text: inboxBody)))
    check asked.reads.len == 1
    check asked.reads[0].cursor == "default"
    check not other
    check mine
    check answered.len == 1
    check answered[0].ok
    check answered[0].value.cursor.known
    check answered[0].value.cursor.cursorVersion == 0

  test "a refused or unreadable read is an error, never an empty inbox":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker, inbox = asked.inboxAsker)
    var answered: seq[DataResult[InboxRead]]
    for _ in 0 ..< 2:
      source.loadInboxRead("default", proc(a: DataResult[InboxRead]) = answered.add a)
    discard source.deliver(viaIpc(HostMessage(kind: hmInboxRead,
      loadId: asked.reads[0].id, ok: false, text: "HTTP 401")))
    discard source.deliver(viaIpc(HostMessage(kind: hmInboxRead,
      loadId: asked.reads[1].id, ok: true, text: "not json")))
    check answered.len == 2
    check not answered[0].ok and "401" in answered[0].error
    check not answered[1].ok and "unreadable inbox" in answered[1].error

  test "a press asks the host, in order, and is answered by its id":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker, inbox = asked.inboxAsker)
    var answers: seq[DataResult[CursorAnswer]]
    source.postInboxCursor("default", CursorPost(direction: pdNext, landedOn: "a"),
      proc(a: DataResult[CursorAnswer]) = answers.add a)
    source.postInboxCursor("default", CursorPost(direction: pdPrev, landedOn: "b"),
      proc(a: DataResult[CursorAnswer]) = answers.add a)
    discard source.deliver(viaIpc(HostMessage(kind: hmCursorAnswer,
      loadId: asked.posts[0].id, ok: true, text: answerBody)))
    discard source.deliver(viaIpc(HostMessage(kind: hmCursorAnswer,
      loadId: asked.posts[1].id, ok: false, text: "HTTP 409")))
    check asked.posts.mapIt(it.post.landedOn) == @["a", "b"]
    check asked.posts[1].post.direction == pdPrev
    check answers.len == 2
    check answers[0].ok and answers[0].value.cursorVersion == 1
    check not answers[1].ok and "409" in answers[1].error

  test "the stream is asked for once, its frames are notices, and a gone stream is said":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker, inbox = asked.inboxAsker)
    var notices: seq[InboxNotice]
    discard source.subscribeInboxNotices(proc(n: DataResult[InboxNotice]): ProgressDelivery =
      if n.ok: notices.add n.value
      pdApplied)
    discard source.subscribeInboxNotices(proc(n: DataResult[InboxNotice]): ProgressDelivery =
      pdApplied)
    discard source.deliver(viaIpc(inboxFrame("resync", """{"reason":"connected"}""", "e:0")))
    discard source.deliver(viaIpc(inboxFrame("changed",
      """{"reasons":["cursor"],"cursors":[],"nextChangeAt":"2030-01-01T00:00:00Z"}""", "e:1")))
    let early = source.tick(nowMs = 1_000)
    let due = source.tick(nowMs = 2_000_000_000_000)
    discard source.deliver(viaIpc(HostMessage(kind: hmStreamGone, stream: hsInbox,
      text: "the server does not serve the inbox stream (HTTP 404)")))
    check asked.follows == 1
    check notices.len == 3
    check notices[0].kind == inResync
    check notices[1].kind == inChanged
    check notices[2].kind == inChanged and notices[2].reasons == @["nextChangeAt"]
    check not early
    check due
    check source.cursor(hsInbox) == "e:1"
    check "404" in source.lastError(hsInbox)

  test "closed: a read and a press answer an error and ask the host nothing":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker, inbox = asked.inboxAsker)
    source.close()
    var readError, postError = ""
    source.loadInboxRead("default", proc(a: DataResult[InboxRead]) = readError = a.error)
    source.postInboxCursor("default", CursorPost(direction: pdNext),
      proc(a: DataResult[CursorAnswer]) = postError = a.error)
    check "closed" in readError
    check "closed" in postError
    check asked.reads.len == 0 and asked.posts.len == 0

  test "with no inbox requests, the inbox is the base source's (the fleet-only window)":
    let asked = InboxAsked()
    let source = newHostFedDataSource(Asked().asker)
    var postError = ""
    source.postInboxCursor("default", CursorPost(direction: pdNext),
      proc(a: DataResult[CursorAnswer]) = postError = a.error)
    check "does not provide" in postError
    check asked.posts.len == 0

# ---------------------------------------------------------------------------
# One session's activity (CTF-M3, the desktop app)
# ---------------------------------------------------------------------------

type SessionsAsked = ref object
  follows: seq[tuple[id: string, follow, alreadyRead: int]]
  unfollows: seq[tuple[id: string, follow: int]]

proc sessionAsker(asked: SessionsAsked): SessionRequests =
  proc follow(id: string; follow, alreadyRead: int) =
    asked.follows.add (id, follow, alreadyRead)
  proc unfollow(id: string; follow: int) = asked.unfollows.add (id, follow)
  SessionRequests(follow: follow, unfollow: unfollow)

proc event(n: int): string =
  ## The `n`th event of a session, as the server sends it.
  $(%*{"type": "status", "status": "running", "note": "event " & $n,
       "timestamp": 1793826000000 + n})

proc count(id: string; follow, n: int): HostMessage =
  HostMessage(kind: hmSessionCount, stream: hsSession, session: id,
              follow: follow, ok: true, text: $n)

proc sessionFrame(id: string; follow, n: int): HostMessage =
  HostMessage(kind: hmFrame, stream: hsSession, session: id, follow: follow,
              event: "session", data: event(n))

proc statusFrame(id, status, cursor: string): HostMessage =
  HostMessage(kind: hmFrame, stream: hsLifecycle, event: "lifecycle",
    id: cursor, data: $(%*{"kind": "session_status_changed", "sessionId": id,
      "status": status, "at": "2026-01-15T10:00:00.000Z"}))

type Loaded = ref object
  answers: seq[DataResult[SessionEventHistory]]

proc loadInto(loaded: Loaded): EventsCallback =
  result = proc(answer: DataResult[SessionEventHistory]) = loaded.answers.add answer

proc notes(history: SessionEventHistory): seq[string] =
  for event in history.rawEvents: result.add event{"note"}.getStr

proc liveOrdinals(source: HostFedDataSource; id: string): (Subscription[FleetFrame], ref seq[int]) =
  let seen = new seq[int]
  let subscription = source.subscribeFleetFrames(proc(
      answer: DataResult[FleetFrame]): ProgressDelivery =
    if answer.ok and answer.value.kind == ffEvent and answer.value.sessionId == id:
      seen[].add answer.value.ordinal
    pdUnchanged)
  (subscription, seen)

suite "a window's session activity, fed by its host":
  test "a load asks the host to follow the session, and its history answers":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let (frames, live) = source.liveOrdinals(sessionA)
    source.loadSessionEvents(sessionA, loaded.loadInto)
    let follow = asked.follows[0].follow
    let answeredEarly = loaded.answers.len
    discard source.deliver(viaIpc(count(sessionA, follow, 2)))
    discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 1)))
    let answeredBeforeHistory = loaded.answers.len
    discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 2)))
    let followingNow = source.following(sessionA)
    discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 3)))
    frames.cancel()
    check asked.follows == @[(sessionA, follow, 0)]
    check answeredEarly == 0
    check answeredBeforeHistory == 0
    check loaded.answers.len == 1
    check loaded.answers[0].ok
    check loaded.answers[0].value.notes == @["event 1", "event 2"]
    check followingNow
    check source.followedLive(sessionA)
    check live[] == @[3]

  test "a second load of a followed session asks nothing more and is answered too":
    let asked = SessionsAsked()
    let first, second = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    source.loadSessionEvents(sessionA, first.loadInto)
    source.loadSessionEvents(sessionA, second.loadInto)
    let follow = asked.follows[0].follow
    discard source.deliver(count(sessionA, follow, 1))
    discard source.deliver(sessionFrame(sessionA, follow, 1))
    check asked.follows.len == 1
    check first.answers.len == 1
    check second.answers.len == 1
    check second.answers[0].value.notes == @["event 1"]

  test "a session the server does not know is missing, never empty, and is no longer followed":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    source.loadSessionEvents(sessionA, loaded.loadInto)
    discard source.deliver(viaIpc(HostMessage(kind: hmSessionCount, stream: hsSession,
      session: sessionA, follow: asked.follows[0].follow, missing: true,
      text: "Harbor session event history failed (HTTP 404): gone")))
    check loaded.answers.len == 1
    check not loaded.answers[0].ok
    check loaded.answers[0].missing
    check not source.following(sessionA)

  test "a refused session is an error that names the refusal":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    source.loadSessionEvents(sessionA, loaded.loadInto)
    discard source.deliver(HostMessage(kind: hmSessionCount, stream: hsSession,
      session: sessionA, follow: asked.follows[0].follow,
      text: "Harbor session event history failed (HTTP 401): unauthorized"))
    check loaded.answers.len == 1
    check not loaded.answers[0].ok
    check not loaded.answers[0].missing
    check "401" in loaded.answers[0].error

  test "unfollowing asks the host to stop, and what the old follow sent after is dropped":
    let asked = SessionsAsked()
    let first, second = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let (frames, live) = source.liveOrdinals(sessionA)
    source.loadSessionEvents(sessionA, first.loadInto)
    let old = asked.follows[0].follow
    source.unfollowSession(sessionA)
    let followingAfter = source.following(sessionA)
    source.loadSessionEvents(sessionA, second.loadInto)
    let renewed = asked.follows[1].follow
    # The old follow's messages, sent before the host stopped it, arrive
    # after the window followed the session again.
    for message in [count(sessionA, old, 2), sessionFrame(sessionA, old, 1),
                    sessionFrame(sessionA, old, 2)]:
      discard source.deliver(viaIpc(message))
    let answeredByOld = second.answers.len
    for message in [count(sessionA, renewed, 2), sessionFrame(sessionA, renewed, 1),
                    sessionFrame(sessionA, renewed, 2)]:
      discard source.deliver(viaIpc(message))
    frames.cancel()
    check asked.unfollows == @[(sessionA, old)]
    check not followingAfter
    check renewed != old
    check first.answers.len == 0
    check answeredByOld == 0
    check second.answers.len == 1
    check second.answers[0].value.notes == @["event 1", "event 2"]
    check live[].len == 0

  test "a session read again from its start resets that session's views only":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    var resetsA, resetsB, fleetResets = 0
    let a = source.subscribeSessionResets(sessionA, proc(
        answer: DataResult[StreamReset]): ProgressDelivery =
      inc resetsA
      pdUnchanged)
    let b = source.subscribeSessionResets(sessionB, proc(
        answer: DataResult[StreamReset]): ProgressDelivery =
      inc resetsB
      pdUnchanged)
    let fleet = source.subscribeResets(proc(
        answer: DataResult[StreamReset]): ProgressDelivery =
      inc fleetResets
      pdUnchanged)
    source.loadSessionEvents(sessionA, loaded.loadInto)
    let follow = asked.follows[0].follow
    discard source.deliver(count(sessionA, follow, 1))
    discard source.deliver(sessionFrame(sessionA, follow, 1))
    discard source.deliver(viaIpc(HostMessage(kind: hmSessionAgain,
      stream: hsSession, session: sessionA, follow: follow, text: "2")))
    let reloaded = Loaded()
    source.loadSessionEvents(sessionA, reloaded.loadInto)
    discard source.deliver(sessionFrame(sessionA, follow, 1))
    discard source.deliver(sessionFrame(sessionA, follow, 2))
    a.cancel()
    b.cancel()
    fleet.cancel()
    check resetsA == 1
    check resetsB == 0
    check fleetResets == 0
    check asked.follows.len == 1
    check reloaded.answers.len == 1
    check reloaded.answers[0].value.notes == @["event 1", "event 2"]

  test "a session read once in a final state is followed again, from what is held, when it leaves it":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let (frames, live) = source.liveOrdinals(sessionA)
    source.loadSessionEvents(sessionA, loaded.loadInto)
    let follow = asked.follows[0].follow
    discard source.deliver(count(sessionA, follow, 2))
    discard source.deliver(sessionFrame(sessionA, follow, 1))
    discard source.deliver(sessionFrame(sessionA, follow, 2))
    discard source.deliver(viaIpc(HostMessage(kind: hmSessionDone,
      stream: hsSession, session: sessionA, follow: follow, text: "completed")))
    let liveWhenDone = source.followedLive(sessionA)
    # Another session's status, and this one's still final: nothing asked.
    discard source.deliver(statusFrame(sessionB, "running", "e1-1"))
    discard source.deliver(statusFrame(sessionA, "completed", "e1-2"))
    let askedWhileFinal = asked.follows.len
    discard source.deliver(statusFrame(sessionA, "running", "e1-3"))
    discard source.deliver(sessionFrame(sessionA, follow, 3))
    frames.cancel()
    check loaded.answers.len == 1
    check not liveWhenDone
    check askedWhileFinal == 1
    check asked.follows.len == 2
    check asked.follows[1] == (sessionA, follow, 2)
    check source.followedLive(sessionA)
    check live[] == @[3]

  test "closed: a load answers an error and asks the host nothing":
    let asked = SessionsAsked()
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    source.close()
    source.loadSessionEvents(sessionA, loaded.loadInto)
    check asked.follows.len == 0
    check loaded.answers.len == 1
    check not loaded.answers[0].ok
    check "closed" in loaded.answers[0].error

  test "closing stops every follow it asked for":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    source.loadSessionEvents(sessionB, Loaded().loadInto)
    source.close()
    check asked.unfollows.len == 2
    check not source.following(sessionA)

  test "with no session requests, a session is the base source's (the fleet-only window)":
    let loaded = Loaded()
    let source = newHostFedDataSource(asker(Asked()))
    source.loadSessionEvents(sessionA, loaded.loadInto)
    check loaded.answers.len == 1
    check not loaded.answers[0].ok
    check not source.following(sessionA)

suite "a fleet list and its selection, fed by its host":
  test "a fleet list's answers for a replaced load, a session no longer selected or a disposed list move nothing":
    # The host answers each load when the test says, as a slow host would:
    # the listing of a load the list replaced, the history of a session the
    # reader selected away from, and both answers still out when the list
    # was disposed are delivered and change nothing.
    const sessionC = "5e551011-0000-4000-8000-0000000000c3"
    let asked = Asked()
    let sessions = SessionsAsked()
    let firstOnly = block:
      let node = parseJson(sessionsJson)
      $(%*{"items": [node["items"][0]]})
    var states: seq[AsyncState]
    var listed, revisions: seq[int]
    var eventStates: seq[AsyncState]
    var eventIds: seq[string]
    var eventNotes: seq[seq[string]]
    proc saw(vm: FleetSnapshotVM) =
      states.add vm.state.val
      listed.add vm.counts.listed
      revisions.add vm.revision.val
      eventStates.add vm.eventsState.val
      eventIds.add vm.selectedEvents.val.sessionId
      eventNotes.add vm.selectedEvents.val.notes
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked), sessions = sessionAsker(sessions))
      let vm = newFleetSnapshotVM(source)
      vm.load()
      vm.load()
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId, firstOnly)))
      vm.saw()                                                    # 0
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[1].loadId)))
      vm.saw()                                                    # 1
      vm.select(sessionA)
      vm.select(sessionB)
      let followA = sessions.follows[0].follow
      let followB = sessions.follows[1].follow
      discard source.deliver(viaIpc(count(sessionA, followA, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionA, followA, 1)))
      vm.saw()                                                    # 2
      discard source.deliver(viaIpc(count(sessionB, followB, 2)))
      discard source.deliver(viaIpc(sessionFrame(sessionB, followB, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionB, followB, 2)))
      vm.saw()                                                    # 3
      vm.load()
      vm.select(sessionC)
      let followC = sessions.follows[2].follow
      vm.saw()                                                    # 4
      vm.dispose()
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[2].loadId, firstOnly)))
      discard source.deliver(viaIpc(count(sessionC, followC, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionC, followC, 1)))
      vm.saw()                                                    # 5
      disposeRoot()
    check asked.loads.len == 3
    check sessions.follows.len == 3
    check states[0] == asLoading and listed[0] == 0 and revisions[0] == 0
    check states[1] == asReady and listed[1] == 48
    check eventStates[1] == asIdle and eventIds[1] == ""
    # A's history came after B was selected: B is still loading, empty.
    check eventStates[2] == asLoading
    check eventIds[2] == sessionB and eventNotes[2].len == 0
    check eventStates[3] == asReady
    check eventIds[3] == sessionB and eventNotes[3] == @["event 1", "event 2"]
    # A reload shows the wait and keeps the list; a new selection waits.
    check states[4] == asLoading and listed[4] == 48
    check eventStates[4] == asLoading and eventIds[4] == sessionC
    check eventNotes[4].len == 0
    # Disposed: neither answer moved it.
    check revisions[5] == revisions[4]
    check listed[5] == 48
    check eventStates[5] == asLoading and eventNotes[5].len == 0

suite "a session timeline, fed by its host":
  test "a timeline's history for a replaced load or a disposed timeline moves nothing":
    # The host delivers each history when the test says: the answer to a
    # load the timeline replaced is not folded a second time, and one that
    # arrives after the timeline was disposed moves nothing.
    let sessions = SessionsAsked()
    type Seen = tuple[state: AsyncState, status: string, revision: int]
    var seenA, seenB: seq[Seen]
    proc saw(vm: SessionTimelineVM; log: var seq[Seen]) =
      log.add (vm.state.val, vm.statusLabel, vm.revision.val)
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(sessions))
      let a = newSessionTimelineVM(source, sessionA)
      a.load()
      a.load()
      let followA = sessions.follows[0].follow
      a.saw(seenA)                                                # 0
      discard source.deliver(viaIpc(count(sessionA, followA, 2)))
      discard source.deliver(viaIpc(sessionFrame(sessionA, followA, 1)))
      a.saw(seenA)                                                # 1
      discard source.deliver(viaIpc(sessionFrame(sessionA, followA, 2)))
      a.saw(seenA)                                                # 2
      let b = newSessionTimelineVM(source, sessionB)
      b.load()
      let followB = sessions.follows[1].follow
      b.saw(seenB)                                                # 0
      b.dispose()
      discard source.deliver(viaIpc(count(sessionB, followB, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionB, followB, 1)))
      b.saw(seenB)                                                # 1
      a.dispose()
      disposeRoot()
    check sessions.follows.len == 2
    check seenA[0].state == asLoading and seenA[0].status == "queued"
    check seenA[1].state == asLoading and seenA[1].revision == seenA[0].revision
    # The history once: one fold of it, not one per load asked.
    check seenA[2].state == asReady and seenA[2].status == "running"
    check seenA[2].revision == seenA[1].revision + 1
    check seenB[0].state == asLoading and seenB[0].status == "queued"
    # Disposed: the late history moved nothing.
    check seenB[1].state == asLoading and seenB[1].status == "queued"
    check seenB[1].revision == seenB[0].revision

suite "readiness marks of the fleet list and the timeline, on fake time":
  test "the fleet list's marks, per load and per selection":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let asked = Asked()
    let sessions = SessionsAsked()
    var fleet, events: seq[int64]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(asked), sessions = sessionAsker(sessions))
      let vm = newFleetSnapshotVM(source)
      vm.load()
      clock.advance(25)
      fleet.add vm.readiness.completeAt("fleet")             # -1: not yet
      discard source.deliver(viaIpc(fleetAnswer(asked.loads[0].loadId)))
      fleet.add vm.readiness.firstAt("fleet")
      fleet.add vm.readiness.completeAt("fleet")
      vm.select(sessionA)
      clock.advance(10)
      events.add vm.eventsReadiness.completeAt("session-events")  # -1
      let follow = sessions.follows[0].follow
      discard source.deliver(viaIpc(count(sessionA, follow, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 1)))
      events.add vm.eventsReadiness.completeAt("session-events")
      # A reload starts the listing's marks again; a failed one marks nothing.
      vm.load()
      fleet.add vm.readiness.completeAt("fleet")             # -1: a new load
      clock.advance(5)
      discard source.deliver(viaIpc(HostMessage(kind: hmFleet,
        loadId: asked.loads[1].loadId, ok: false, text: "refused (HTTP 503)")))
      fleet.add vm.readiness.completeAt("fleet")             # -1: failed
      # The selection's marks are its own: the reload left them.
      events.add vm.eventsReadiness.completeAt("session-events")
      vm.dispose()
      disposeRoot()
    check fleet == @[-1'i64, 25, 25, -1, -1]
    check events == @[-1'i64, 10, 10]

  test "the timeline's marks, per load; a session the source does not hold marks nothing":
    let clock = newFakeAsyncContext()
    clock.install()
    defer: clock.uninstall()
    let sessions = SessionsAsked()
    var activity: seq[int64]
    var chained: seq[bool]
    var unknown: seq[bool]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(sessions))
      let vm = newSessionTimelineVM(source, sessionA)
      vm.load()
      clock.advance(30)
      activity.add vm.readiness.completeAt("activity")       # -1
      let follow = sessions.follows[0].follow
      discard source.deliver(viaIpc(count(sessionA, follow, 1)))
      discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 1)))
      activity.add vm.readiness.firstAt("activity")
      activity.add vm.readiness.completeAt("activity")
      # This source serves neither link spans nor test runs: unmarked.
      chained.add vm.readiness.has("activity-links")
      chained.add vm.readiness.has("activity-test-runs")
      let gone = newSessionTimelineVM(source, sessionB)
      gone.load()
      discard source.deliver(viaIpc(HostMessage(kind: hmSessionCount, stream: hsSession,
        session: sessionB, follow: sessions.follows[1].follow, missing: true,
        text: "Harbor session event history failed (HTTP 404): gone")))
      unknown.add gone.unresolvable.val.len > 0
      unknown.add gone.readiness.has("activity")
      gone.dispose()
      vm.dispose()
      disposeRoot()
    check activity == @[-1'i64, 30, 30]
    check chained == @[false, false]
    check unknown == @[true, false]

# ---------------------------------------------------------------------------
# The operator's actions (CTF-M13, the desktop app): the window builds the
# request with no key and the host sends it
# ---------------------------------------------------------------------------

type ActionsAsked = ref object
  requests: seq[HostActionRequest]

proc actionAsker(asked: ActionsAsked): ActionRequest =
  result = proc(request: HostActionRequest) =
    # Through the text IPC carries, as the host receives it.
    asked.requests.add decodeActionRequest(encodeActionRequest(request))

type Answered = ref object
  answers: seq[DataResult[ActionReceipt]]

proc answerInto(answered: Answered): ActionCallback =
  result = proc(answer: DataResult[ActionReceipt]) = answered.answers.add answer

proc actionAnswer(id: int; ok: bool; text: string; missing = false): HostMessage =
  HostMessage(kind: hmActionAnswer, loadId: id, ok: ok, text: text,
    missing: missing)

suite "a window's actions, sent by its host":
  test "an action asks the host with its route and body, and is answered by its id":
    let asked = ActionsAsked()
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    let action = answerQuestion("s1", "q1", text = "use the cache")
    source.submitAction(action, answered.answerInto)
    check answered.answers.len == 0           # never inside the call
    check asked.requests.len == 1
    let request = asked.requests[0]
    check (request.httpMethod, request.path) == routeOf(action)
    check parseJson(request.body) == %*{"response": {"text": "use the cache"}}
    check request.what == $oaAnswerQuestion
    check source.deliver(actionAnswer(request.id, true,
      "accepted by Agent Harbor").viaIpc)
    check answered.answers.len == 1
    check answered.answers[0].ok
    check answered.answers[0].value.action.kind == oaAnswerQuestion
    check answered.answers[0].value.message == "accepted by Agent Harbor"
    # Answered once: a second answer for the id moves nothing.
    check not source.deliver(actionAnswer(request.id, true, "again").viaIpc)
    check answered.answers.len == 1

  test "a refusal is a failure with the host's reason; a 404 is missing":
    let asked = ActionsAsked()
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    source.submitAction(stopSession("gone"), answered.answerInto)
    source.submitAction(answerQuestion("s1", "q1", text = "x"), answered.answerInto)
    check asked.requests.len == 2
    check asked.requests[0].id != asked.requests[1].id
    discard source.deliver(actionAnswer(asked.requests[1].id, false,
      "Agent Harbor refused the answer (HTTP 200, question_not_held)").viaIpc)
    discard source.deliver(actionAnswer(asked.requests[0].id, false,
      "Agent Harbor refused the stop (HTTP 404)", missing = true).viaIpc)
    check answered.answers.len == 2
    check not answered.answers[0].ok
    check "question_not_held" in answered.answers[0].error
    check not answered.answers[0].missing
    check not answered.answers[1].ok
    check answered.answers[1].missing
    check answered.answers[1].value.action.kind == oaStopSession

  test "the password goes to the host in the request only, never in the receipt":
    let asked = ActionsAsked()
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    source.submitAction(decideApproval("s1", "5", adApprove, password = "hunter2"),
      answered.answerInto)
    check "hunter2" in asked.requests[0].body
    discard source.deliver(actionAnswer(asked.requests[0].id, true, "ok").viaIpc)
    check not answered.answers[0].value.action.password.isSet
    check "hunter2" notin $answered.answers[0].value.action

  test "an action the window does not send asks nothing and fails on the next tick":
    let asked = ActionsAsked()
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    source.submitAction(launchTask("new work", @[("repository", "r")]),
      answered.answerInto)
    check asked.requests.len == 0
    check answered.answers.len == 0
    discard source.tick()
    check answered.answers.len == 1
    check not answered.answers[0].ok
    check $oaLaunchTask in answered.answers[0].error

  test "an answer for an action the window did not send is ignored":
    let source = newHostFedDataSource(Asked().asker, actions = ActionsAsked().actionAsker)
    check not source.deliver(actionAnswer(41, true, "ok").viaIpc)

  test "closed: an action answers an error at once and asks the host nothing":
    let asked = ActionsAsked()
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    source.close()
    source.submitAction(stopSession("s1"), answered.answerInto)
    check answered.answers.len == 1
    check "closed" in answered.answers[0].error
    check asked.requests.len == 0

  test "with no action requests, actions are the base source's":
    let answered = Answered()
    let source = newHostFedDataSource(Asked().asker)
    source.submitAction(stopSession("s1"), answered.answerInto)
    check answered.answers.len == 1
    check "does not provide" in answered.answers[0].error

  test "an action's request id goes to the host; an answer that never came back is not confirmed":
    let asked = ActionsAsked()
    let source = newHostFedDataSource(Asked().asker, actions = asked.actionAsker)
    let tracker = newActionTracker()
    let action = answerQuestion("s1", "q1", text = "use the cache", itemId = "i1")
    check tracker.submit(source, action)
    let key = tracker.entryOf(action.targetOf).idempotencyKey
    check key.len == 36
    check asked.requests[0].idempotencyKey == key   # the host's Idempotency-Key
    var lost = actionAnswer(asked.requests[0].id, false,
      "the answer-question was not answered: socket hang up")
    lost.unconfirmed = true
    check source.deliver(lost.viaIpc)
    check tracker.statusOf(action.targetOf) == astNotConfirmed
    check tracker.entryOf(action.targetOf).reason ==
      "the answer-question was not answered: socket hang up"
    # Retry: a new request to the host, the same write.
    check tracker.retry(source, action.targetOf)
    check asked.requests.len == 2
    check asked.requests[1].id != asked.requests[0].id
    check asked.requests[1].idempotencyKey == key
    check source.deliver(actionAnswer(asked.requests[1].id, true,
      "accepted by Agent Harbor").viaIpc)
    check tracker.statusOf(action.targetOf) == astConfirmed
    # A refusal is never taken for a lost answer.
    let other = stopSession("s2")
    check tracker.submit(source, other)
    check asked.requests[2].idempotencyKey notin [key, ""]
    check source.deliver(actionAnswer(asked.requests[2].id, false,
      "Agent Harbor refused the stop (HTTP 409)").viaIpc)
    check tracker.statusOf(other.targetOf) == astFailed

suite "an action's request and answer, as IPC carries them":
  test "a request and an answer round-trip through their text":
    let request = HostActionRequest(id: 7, httpMethod: "PUT",
      path: "/api/v1/sessions/s1/viewing", body: "", what: "mark-viewing")
    check decodeActionRequest(encodeActionRequest(request)) == request
    let answer = HostMessage(kind: hmActionAnswer, loadId: 7, ok: false,
      text: "refused", missing: true)
    let back = answer.viaIpc
    check back.kind == hmActionAnswer
    check back.loadId == 7 and not back.ok and back.missing
    check back.text == "refused"
    check not back.unconfirmed

  test "a request id and a lost answer round-trip too":
    let request = HostActionRequest(id: 8, httpMethod: "POST",
      path: "/api/v1/sessions/s1/stop", body: "", what: "stop-session",
      idempotencyKey: "0f8fad5b-d9cb-469f-a165-70867728950e")
    check decodeActionRequest(encodeActionRequest(request)) == request
    let lost = HostMessage(kind: hmActionAnswer, loadId: 8, ok: false,
      text: "the stop-session was not answered: no answer within 30 s",
      unconfirmed: true)
    let back = lost.viaIpc
    check back.unconfirmed and not back.ok and not back.missing
    check back.text == lost.text

  test "a request id that is no header value is refused":
    for key in ["two\r\nX-Injected: 1", "with space", "caf\xC3\xA9", "k".repeat(256)]:
      let request = HostActionRequest(id: 9, httpMethod: "POST",
        path: "/api/v1/sessions/s1/stop", what: "stop-session", idempotencyKey: key)
      expect ValueError:
        checkActionRequest(request)
      expect ValueError:
        discard decodeActionRequest(encodeActionRequest(request))
    checkActionRequest(HostActionRequest(id: 9, httpMethod: "POST",
      path: "/api/v1/sessions/s1/stop", what: "stop-session",
      idempotencyKey: "k".repeat(255)))

  test "a request the host must not send is refused, naming why":
    for text in [
        """{"id":1,"method":"POST","path":"http://elsewhere/api/v1/x","body":"","what":"w"}""",
        """{"id":1,"method":"POST","path":"/etc/passwd","body":"","what":"w"}""",
        """{"id":1,"method":"DELETE","path":"/api/v1/sessions/s1","body":"","what":"w"}""",
        """{"method":"POST","path":"/api/v1/sessions/s1/stop","body":"","what":"w"}""",
        "not json"]:
      expect ValueError:
        discard decodeActionRequest(text)

# ---------------------------------------------------------------------------
# A followed session's connection (the timeline's badge)
# ---------------------------------------------------------------------------

proc sessionMessage(kind: HostMessageKind; id: string; follow: int;
                    text = ""): HostMessage =
  HostMessage(kind: kind, stream: hsSession, session: id, follow: follow,
              text: text)

type ConnectionLog = ref object
  states: seq[SessionConnection]

proc listen(source: HostFedDataSource; id: string;
            log: ConnectionLog): Subscription[SessionConnection] =
  source.subscribeSessionConnection(id, proc(
      answer: DataResult[SessionConnection]): ProgressDelivery =
    if answer.ok: log.states.add answer.value
    pdApplied)

suite "a followed session's connection, fed by its host":
  test "each change of a session's follow reaches that session's subscribers, in order, once":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let logA, logB = ConnectionLog()
    var now: seq[SessionConnection]
    now.add source.sessionConnection(sessionA)                    # not followed
    let a = source.listen(sessionA, logA)
    let b = source.listen(sessionB, logB)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    now.add source.sessionConnection(sessionA)                    # asked
    let follow = asked.follows[0].follow
    for message in [sessionMessage(hmConnecting, sessionA, follow),
                    count(sessionA, follow, 1),
                    sessionMessage(hmConnected, sessionA, follow),
                    sessionFrame(sessionA, follow, 1)]:
      discard source.deliver(viaIpc(message))
    now.add source.sessionConnection(sessionA)                    # delivering
    for message in [sessionMessage(hmDisconnected, sessionA, follow,
                                   "the session's stream ended"),
                    sessionMessage(hmConnecting, sessionA, follow)]:
      discard source.deliver(viaIpc(message))
    now.add source.sessionConnection(sessionA)                    # between
    discard source.deliver(viaIpc(sessionMessage(hmConnected, sessionA, follow)))
    source.unfollowSession(sessionA)
    now.add source.sessionConnection(sessionA)                    # unfollowed
    a.cancel()
    b.cancel()
    check now == @[scDisconnected, scConnecting, scConnected, scReconnecting,
                   scDisconnected]
    check logA.states == @[scConnecting, scConnected, scReconnecting,
                           scConnected, scDisconnected]
    check logB.states.len == 0

  test "a later connection that has not delivered yet is reconnecting":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let log = ConnectionLog()
    let subscription = source.listen(sessionA, log)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    let follow = asked.follows[0].follow
    # The first connection fails before it delivers; the second opens.
    for message in [sessionMessage(hmConnecting, sessionA, follow),
                    sessionMessage(hmConnecting, sessionA, follow)]:
      discard source.deliver(message)
    subscription.cancel()
    check log.states == @[scConnecting, scReconnecting]
    check source.sessionConnection(sessionA) == scReconnecting

  test "a session read once in a final state is disconnected, and reconnecting when it leaves it":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let log = ConnectionLog()
    let subscription = source.listen(sessionA, log)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    let follow = asked.follows[0].follow
    for message in [count(sessionA, follow, 1), sessionFrame(sessionA, follow, 1),
                    sessionMessage(hmSessionDone, sessionA, follow, "completed")]:
      discard source.deliver(viaIpc(message))
    let whenDone = source.sessionConnection(sessionA)
    discard source.deliver(statusFrame(sessionA, "running", "e2-1"))
    let whenResumed = source.sessionConnection(sessionA)
    for message in [sessionMessage(hmConnecting, sessionA, follow),
                    sessionMessage(hmConnected, sessionA, follow)]:
      discard source.deliver(viaIpc(message))
    subscription.cancel()
    check whenDone == scDisconnected
    check whenResumed == scReconnecting
    check log.states == @[scConnecting, scDisconnected, scReconnecting,
                          scConnected]

  test "a refused session is an error, an unknown one disconnected, and a later load asks again":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let logA, logB = ConnectionLog()
    let a = source.listen(sessionA, logA)
    let b = source.listen(sessionB, logB)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    source.loadSessionEvents(sessionB, Loaded().loadInto)
    discard source.deliver(HostMessage(kind: hmSessionCount, stream: hsSession,
      session: sessionA, follow: asked.follows[0].follow,
      text: "Harbor session event history failed (HTTP 401): unauthorized"))
    discard source.deliver(HostMessage(kind: hmSessionCount, stream: hsSession,
      session: sessionB, follow: asked.follows[1].follow, missing: true,
      text: "Harbor session event history failed (HTTP 404): gone"))
    let refused = source.sessionConnection(sessionA)
    let unknown = source.sessionConnection(sessionB)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    a.cancel()
    b.cancel()
    check refused == scError
    check unknown == scDisconnected
    check logA.states == @[scConnecting, scError, scConnecting]
    check logB.states == @[scConnecting, scDisconnected]

  test "closing tells each session's subscribers it is disconnected, then nothing more":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    let logA, logB, logC = ConnectionLog()
    let a = source.listen(sessionA, logA)
    let b = source.listen(sessionB, logB)
    let c = source.listen(newId, logC)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    source.loadSessionEvents(sessionB, Loaded().loadInto)
    discard source.deliver(sessionMessage(hmConnected, sessionB,
                                          asked.follows[1].follow))
    source.close()
    let afterClose = source.sessionConnection(sessionA)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    check logA.states == @[scConnecting, scDisconnected]
    check logB.states == @[scConnecting, scConnected, scDisconnected]
    # Never followed: already disconnected, so nothing to say.
    check logC.states.len == 0
    check afterClose == scDisconnected
    # The load after the close answered an error and told nobody anything.
    check source.sessionConnection(sessionA) == scDisconnected
    a.cancel()
    b.cancel()
    c.cancel()

  test "with no session requests, the window has no session connection (the base source's)":
    let source = newHostFedDataSource(asker(Asked()))
    let log = ConnectionLog()
    let subscription = source.listen(sessionA, log)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    check source.sessionConnection(sessionA) == scNone
    check subscription.active
    check log.states.len == 0
    subscription.cancel()

  test "a timeline's badge follows its session's follow, from before its load":
    let sessions = SessionsAsked()
    var badges: seq[string]
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(sessions))
      let vm = newSessionTimelineVM(source, sessionA)
      createEffect proc() =
        badges.add vm.connection.val
      vm.load()
      let follow = sessions.follows[0].follow
      for message in [sessionMessage(hmConnecting, sessionA, follow),
                      count(sessionA, follow, 1),
                      sessionMessage(hmConnected, sessionA, follow),
                      sessionFrame(sessionA, follow, 1),
                      sessionMessage(hmDisconnected, sessionA, follow, "reset"),
                      sessionMessage(hmConnecting, sessionA, follow),
                      sessionMessage(hmConnected, sessionA, follow)]:
        discard source.deliver(viaIpc(message))
      vm.dispose()
      source.close()
      disposeRoot()
    check badges == @["Disconnected", "Connecting", "Connected", "Reconnecting",
                      "Connected"]

# ---------------------------------------------------------------------------
# Closing ends the subscriptions it held
# ---------------------------------------------------------------------------

type Counted = ref object
  calls: int
  connections: seq[SessionConnection]

proc counting[T](counted: Counted): FeedCallback[T] =
  result = proc(answer: DataResult[T]): ProgressDelivery =
    inc counted.calls
    when T is SessionConnection:
      if answer.ok: counted.connections.add answer.value
    pdApplied

suite "closing a window's source ends its subscriptions":
  test "every handle made before close reads inactive, and nothing reaches it after":
    let asked = SessionsAsked()
    let inbox = InboxAsked()
    let source = newHostFedDataSource(asker(Asked()), inbox = inbox.inboxAsker,
                                      sessions = sessionAsker(asked))
    let counted = Counted()
    let frames = source.subscribeFleetFrames(counting[FleetFrame](counted))
    let resets = source.subscribeResets(counting[StreamReset](counted))
    let notices = source.subscribeInboxNotices(counting[InboxNotice](counted))
    let sessionResets = source.subscribeSessionResets(sessionA,
      counting[StreamReset](counted))
    let followed = source.subscribeSessionConnection(sessionA,
      counting[SessionConnection](counted))
    let neverFollowed = source.subscribeSessionConnection(newId,
      counting[SessionConnection](counted))
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    let follow = asked.follows[0].follow
    # The control: every handle is active while the source is open.
    let activeBefore = frames.active and resets.active and notices.active and
      sessionResets.active and followed.active and neverFollowed.active
    let callsBefore = counted.calls
    source.close()
    let callsAtClose = counted.calls
    let ended = [frames.active, resets.active, notices.active,
                 sessionResets.active, followed.active, neverFollowed.active]
    # Every kind of message a host posts, after the close.
    discard source.deliver(viaIpc(created(newId, "e1-49")))
    discard source.deliver(viaIpc(resync("e1-50")))
    discard source.deliver(viaIpc(inboxFrame("changed",
      """{"reasons":["cursor"],"cursors":[]}""", "e:1")))
    discard source.deliver(viaIpc(sessionMessage(hmConnected, sessionA, follow)))
    discard source.deliver(viaIpc(sessionFrame(sessionA, follow, 1)))
    discard source.tick(nowMs = 2_000_000_000_000)
    check activeBefore
    check callsBefore == 1                      # the load's scConnecting
    # The close told the followed session's subscriber it is disconnected,
    # once; the never-followed session was already disconnected.
    check callsAtClose == 2
    check counted.connections == @[scConnecting, scDisconnected]
    check ended == [false, false, false, false, false, false]
    check counted.calls == callsAtClose
    # Cancelling an ended handle is harmless and leaves it ended.
    frames.cancel()
    resets.cancel()
    notices.cancel()
    sessionResets.cancel()
    followed.cancel()
    neverFollowed.cancel()
    check not frames.active and not followed.active
    check counted.calls == callsAtClose

  test "a subscriber that cancels its own handle in the close's delivery is safe":
    let asked = SessionsAsked()
    let source = newHostFedDataSource(asker(Asked()), sessions = sessionAsker(asked))
    var told: seq[SessionConnection]
    var own: Subscription[SessionConnection]
    var cancelledInside = false
    own = source.subscribeSessionConnection(sessionA, proc(
        answer: DataResult[SessionConnection]): ProgressDelivery =
      if answer.ok: told.add answer.value
      if answer.ok and answer.value == scDisconnected:
        own.cancel()
        own.cancel()
        cancelledInside = true
      pdApplied)
    let other = source.subscribeSessionConnection(sessionA, proc(
        answer: DataResult[SessionConnection]): ProgressDelivery =
      if answer.ok: told.add answer.value
      pdApplied)
    source.loadSessionEvents(sessionA, Loaded().loadInto)
    source.close()
    let ownEnded = not own.active
    let otherEnded = not other.active
    own.cancel()
    other.cancel()
    check cancelledInside
    check told == @[scConnecting, scConnecting, scDisconnected, scDisconnected]
    check ownEnded
    # The close ended the other subscriber's handle too, though it never
    # cancelled it itself.
    check otherEnded
    check not own.active and not other.active

  test "a feed over the source reads unsubscribed after close":
    var before, after, afterOwnClose = true
    createRoot proc(disposeRoot: proc()) =
      let source = newHostFedDataSource(asker(Asked()))
      let feed = newSourceFeed[FleetFrame]()
      feed.openFleetFrames(source, proc(frame: FleetFrame): bool = true)
      before = feed.subscribed
      source.close()
      after = feed.subscribed
      feed.close()
      afterOwnClose = feed.subscribed
      disposeRoot()
    check before
    check not after
    check not afterOwnClose

  test "a subscription made after close is ended at once and answers nothing":
    # Both shapes of the source: with every host request (the session and
    # inbox subscriptions take the source's own paths) and with none (they
    # fall back to the base source's, which never ends a handle or answers
    # that the source does not provide the events).
    let asked = SessionsAsked()
    let inbox = InboxAsked()
    let full = newHostFedDataSource(asker(Asked()), inbox = inbox.inboxAsker,
                                    sessions = sessionAsker(asked))
    let bare = newHostFedDataSource(asker(Asked()))
    let counted = Counted()
    # The control: the same subscriptions, made before the close, are active.
    var activeBefore = true
    for source in [full, bare]:
      let handles = [
        source.subscribeFleetFrames(counting[FleetFrame](counted)).active,
        source.subscribeResets(counting[StreamReset](counted)).active,
        source.subscribeSessionResets(sessionA,
          counting[StreamReset](counted)).active,
        source.subscribeSessionConnection(sessionA,
          counting[SessionConnection](counted)).active]
      for active in handles: activeBefore = activeBefore and active
    activeBefore = activeBefore and full.subscribeInboxNotices(
      counting[InboxNotice](counted)).active
    let followsBefore = inbox.follows
    full.close()
    bare.close()
    var after: seq[bool]
    for source in [full, bare]:
      after.add source.subscribeFleetFrames(counting[FleetFrame](counted)).active
      after.add source.subscribeResets(counting[StreamReset](counted)).active
      after.add source.subscribeInboxNotices(counting[InboxNotice](counted)).active
      after.add source.subscribeSessionResets(sessionA,
        counting[StreamReset](counted)).active
      after.add source.subscribeSessionConnection(sessionA,
        counting[SessionConnection](counted)).active
    let callsAfterSubscribing = counted.calls
    discard full.deliver(viaIpc(created(newId, "e1-49")))
    discard full.deliver(viaIpc(resync("e1-50")))
    discard full.deliver(viaIpc(inboxFrame("changed",
      """{"reasons":["cursor"],"cursors":[]}""", "e:1")))
    discard full.tick(nowMs = 2_000_000_000_000)
    check activeBefore
    check followsBefore == 1
    check after == newSeq[bool](10)
    # Nothing answered the late subscribers, not even an error, and the host
    # was not asked to follow the inbox again.
    check callsAfterSubscribing == 0
    check counted.calls == 0
    check inbox.follows == followsBefore

  test "a subscriber that closes the source mid-delivery stops the later ones":
    # Nothing is delivered after close, including the rest of the delivery
    # the close happened in.
    let source = newHostFedDataSource(asker(Asked()))
    var seen: seq[string]
    let first = source.subscribeFleetFrames(proc(
        answer: DataResult[FleetFrame]): ProgressDelivery =
      seen.add "first"
      source.close()
      pdApplied)
    let second = source.subscribeFleetFrames(proc(
        answer: DataResult[FleetFrame]): ProgressDelivery =
      seen.add "second"
      pdApplied)
    discard source.deliver(viaIpc(created(newId, "e1-49")))
    check seen == @["first"]
    check not first.active and not second.active
    check second.refused == 1
