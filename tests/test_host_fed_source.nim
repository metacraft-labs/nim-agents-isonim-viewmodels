## `HostFedDataSource`: the data source of a window whose host follows the
## Agent Harbor server for it (manager decision D92: in a desktop app the
## main process follows the server and forwards what it reads to each window
## over IPC). The window's source asks the host for the fleet and is handed
## the host's messages; the session strip reads it as it reads any source.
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
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/[host_messages, host_fed_source]

const
  sessionsJson = staticRead("../fixtures/agent-harbor/fleet/sessions.json")
  firstId = "c43bad2a-276d-40d4-a1e5-19fa40e9e482"
  newId = "0e5f00d1-0000-4000-8000-0000000000aa"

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

suite "the messages, as IPC carries them":
  test "every kind round-trips through its text":
    let messages = @[
      HostMessage(kind: hmConnecting, stream: hsLifecycle),
      HostMessage(kind: hmConnected, stream: hsLifecycle),
      HostMessage(kind: hmDisconnected, stream: hsLifecycle, text: "stalled"),
      created(newId, "e1-7"),
      HostMessage(kind: hmFleet, loadId: 3, ok: false, text: "refused"),
      fleetAnswer(4)]
    for message in messages:
      check viaIpc(message) == message

  test "a text that is not a message is refused, naming why":
    for text in ["", "not json", "[]", """{"kind": "nonsense"}""",
                 """{"kind": "fleet", "loadId": "x"}"""]:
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
