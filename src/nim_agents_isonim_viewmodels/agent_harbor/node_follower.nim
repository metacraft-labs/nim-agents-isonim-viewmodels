## The host's half of a window's Agent Harbor source, on Node: it follows
## the server and posts what it reads as `host_messages`.
##
## In a desktop app the main process follows the server for every window
## (manager decision D92), and Electron's main process is JavaScript on
## Node, where the native `LiveDataSource` (worker threads, a blocking feed)
## cannot run. This follower does the same work with Node's own `fetch`:
##
## - `load` reads the newest page of `GET /api/v1/sessions` and posts an
##   `hmFleet` message with its id: `ok` and the page (`items`, `total`) as
##   JSON, or the error. A refusal (401) is an error, never an empty fleet.
## - From construction until `close`, it follows
##   `GET /api/v1/session-lifecycle/events`, posting `hmConnecting`, then
##   `hmConnected` with the first frame, every frame as sent (`hmFrame`), and
##   `hmDisconnected` with the reason when the feed ends, fails, is refused
##   or stays silent past `readTimeoutMs`. It then connects again from the
##   last cursor it read, so the server replays what was missed; between
##   attempts that delivered nothing it waits `minBackoffMs`, doubling to
##   `maxBackoffMs`, and a connection that delivered a frame resets the wait.
##
## And the operator's inbox (CTF-M7), for the windows' `InboxVM`s:
##
## - `followInbox` follows `GET /api/v1/inbox/events` from then until
##   `close`, posting on `hsInbox` as the lifecycle feed posts, and
##   reconnecting the same way (with `Last-Event-ID`; the stream starts over
##   with a `resync` either way). A server that answers 404 has no inbox
##   stream: `hmStreamGone`, once, and it is not asked again.
## - `readInbox` reads `GET /api/v1/inbox?cursor=` and posts `hmInboxRead`
##   with its id: `ok` and the body, or the error.
## - `postCursor` sends a press (`POST /api/v1/inbox/cursors/{name}/next|prev`)
##   after every press asked for before it, one at a time, and posts each
##   answer as `hmCursorAnswer` with its id.
##
## Every message goes to the `HostPost` callback, on Node's event loop; the
## host forwards each to its windows (over IPC, as `encodeHostMessage`
## text), whose `HostFedDataSource` delivers it. Nothing is posted after
## `close` returns.
##
## The requests are nim-agent-harbor's (`listSessionsRequest`,
## `lifecycleRequest`), read the way its client reads them
## (`sessionListPageOf`, `SseReader`), so the wire is described there only.
## The key is whatever the host passes, which is only what is set through
## the front-end's own surfaces.
##
## JavaScript on Node only (Node 18 or later: `fetch`, `AbortController`,
## `TextDecoder`).

when not defined(js):
  {.error: "node_follower runs in a Node process; native hosts use live_source".}

import std/[json, strutils]
import nim_everywhere
import nim_agent_harbor
import nim_agents/agent_harbor/[fleet_records, inbox_cursor]
import ./host_messages

export host_messages

type
  HostPost* = proc(message: HostMessage) {.closure.}
    ## Receives each message the follower posts.

  Feed = ref object
    ## One stream the follower follows, and its reconnection state.
    kind: HostStream
    cursor: string        ## the lifecycle feed's cursor; the inbox's last id
    wait: int
    connections: int
    stream: JsObjectRef   ## the open feed's AbortController
    timer: JsObjectRef    ## the reconnect timer
    gone: bool            ## the server does not serve it (the inbox's 404)

  PostJob = object
    id: int
    name: string
    move: InboxCursorMove

  NodeHarborFollower* = ref object
    client: HarborClient
    post: HostPost
    readTimeoutMs, minBackoffMs, maxBackoffMs: int
    lifecycle: Feed
    inbox: Feed           ## nil until `followInbox`
    posts: seq[PostJob]   ## presses waiting for the one in flight
    posting: bool
    closed: bool

  JsObjectRef = ref object  ## an opaque JavaScript object

# ---------------------------------------------------------------------------
# Node bindings: the three things the follower asks of Node
# ---------------------------------------------------------------------------

proc nodeFetchText(httpMethod, url: cstring; names, values: seq[cstring];
    body: cstring; done: proc(status: int; body, error: cstring)) {.importjs: """
  ((httpMethod, url, names, values, body, done) => {
    const headers = {};
    names.forEach((n, i) => { headers[n] = values[i]; });
    const init = {method: httpMethod, headers};
    if (httpMethod !== 'GET' && body.length > 0) init.body = body;
    fetch(url, init)
      .then(r => r.text().then(text => done(r.status, text, '')))
      .catch(e => done(0, '', String((e && e.message) || e)));
  })(#, #, #, #, #, #)""".}
  ## Send the request and call `done` once: the status and body, or status 0
  ## and why the request failed.

proc nodeFollowStream(url: cstring; names, values: seq[cstring]; stallMs: int;
    onRefused: proc(status: int; body: cstring);
    onText: proc(text: cstring);
    onEnd: proc(error: cstring)): JsObjectRef {.importjs: """
  ((url, names, values, stallMs, onRefused, onText, onEnd) => {
    const headers = {};
    names.forEach((n, i) => { headers[n] = values[i]; });
    const controller = new AbortController();
    let ended = false, stall = null, stalled = false;
    const finish = (why) => {
      if (ended) return;
      ended = true;
      if (stall) clearTimeout(stall);
      onEnd(why);
    };
    const arm = () => {
      if (stall) clearTimeout(stall);
      stall = setTimeout(() => { stalled = true; controller.abort(); }, stallMs);
    };
    arm();
    fetch(url, {method: 'GET', headers, signal: controller.signal})
      .then(async (r) => {
        if (r.status < 200 || r.status >= 300) {
          const body = await r.text().catch(() => '');
          if (!controller.signal.aborted || stalled) {
            ended = true;
            if (stall) clearTimeout(stall);
            onRefused(r.status, body);
          }
          return;
        }
        const reader = r.body.getReader();
        const decoder = new TextDecoder();
        for (;;) {
          const {done, value} = await reader.read();
          if (done) break;
          arm();
          if (!controller.signal.aborted) onText(decoder.decode(value, {stream: true}));
        }
        finish('the feed ended');
      })
      .catch(e => finish(stalled ? 'the feed stalled' :
                         String((e && e.message) || e)));
    controller.__stop = () => { ended = true; if (stall) clearTimeout(stall);
                                controller.abort(); };
    return controller;
  })(#, #, #, #, #, #, #)""".}
  ## Opens `url` as an event stream. A refusal calls `onRefused` once; the
  ## body arrives as text through `onText`; the end of the stream, a failure
  ## or `stallMs` without a byte calls `onEnd` once, with why. Returns the
  ## stream's AbortController.

proc nodeStop(controller: JsObjectRef) {.importjs: "#.__stop()".}
proc nodeSetTimeout(ms: int; callback: proc()): JsObjectRef {.importjs:
  "((ms, cb) => setTimeout(cb, ms))(#, #)".}
proc nodeClearTimeout(timer: JsObjectRef) {.importjs: "clearTimeout(#)".}

proc headerArrays(request: HttpRequest): (seq[cstring], seq[cstring]) =
  for item in request.headers:
    result[0].add cstring(item.name)
    result[1].add cstring(item.value)

# ---------------------------------------------------------------------------
# The follower
# ---------------------------------------------------------------------------

proc noTransport(): HttpTransport =
  ## The client only builds requests here; Node's `fetch` carries them.
  result = proc(req: HttpRequest): HttpResponse =
    raise newException(HarborError, "the Node follower carries its own requests")

proc send(follower: NodeHarborFollower; message: HostMessage) =
  if not follower.closed: follower.post(message)

proc connect(follower: NodeHarborFollower; feed: Feed)

proc scheduleReconnect(follower: NodeHarborFollower; feed: Feed; delivered: bool) =
  if follower.closed or feed.gone: return
  if delivered: feed.wait = follower.minBackoffMs
  let wait = feed.wait
  if not delivered:
    feed.wait = min(feed.wait * 2, follower.maxBackoffMs)
  let target = follower
  feed.timer = nodeSetTimeout(wait, proc() =
    feed.timer = nil
    target.connect(feed))

proc connect(follower: NodeHarborFollower; feed: Feed) =
  if follower.closed or feed.gone: return
  inc feed.connections
  follower.send HostMessage(kind: hmConnecting, stream: feed.kind)
  let request = case feed.kind
    of hsLifecycle: follower.client.lifecycleRequest(feed.cursor)
    of hsInbox: follower.client.inboxEventsRequest(lastEventId = feed.cursor)
  let (names, values) = request.headerArrays
  let target = follower
  var reader = initSseReader()
  var frame: SseFrame
  var pending = ""
  var delivered = false
  var ended = false
  proc onLine(line: string) =
    if reader.feedLine(line, frame):
      if not delivered:
        delivered = true
        target.send HostMessage(kind: hmConnected, stream: feed.kind)
      case feed.kind
      of hsLifecycle:
        # The cursor to resume from: a lifecycle frame's id, or the cursor in
        # a resync or caught_up frame's data.
        let decoded = lifecycleFrameOf(frame.event, frame.data, frame.id)
        if decoded.cursor.len > 0: feed.cursor = decoded.cursor
      of hsInbox:
        # Sent back as `Last-Event-ID` on a reconnection.
        if frame.id.len > 0: feed.cursor = frame.id
      target.send HostMessage(kind: hmFrame, stream: feed.kind,
        event: frame.event, data: frame.data, id: frame.id)
      frame = SseFrame()
  proc ending(why: string) =
    if ended or target.closed: return
    ended = true
    feed.stream = nil
    target.send HostMessage(kind: hmDisconnected, stream: feed.kind, text: why)
    target.scheduleReconnect(feed, delivered)
  feed.stream = nodeFollowStream(cstring request.url, names, values,
    follower.readTimeoutMs,
    proc(status: int; body: cstring) =
      if feed.kind == hsInbox and status == 404:
        # A server without the inbox stream: said once, never asked again.
        ended = true
        feed.stream = nil
        feed.gone = true
        target.send HostMessage(kind: hmStreamGone, stream: hsInbox,
          text: "the server does not serve the inbox stream (HTTP 404): " & $body)
        return
      let what = if feed.kind == hsInbox: "Harbor inbox stream"
                 else: "Harbor session lifecycle feed"
      ending(what & " failed (HTTP " & $status & "): " & $body),
    proc(text: cstring) =
      if target.closed: return
      pending.add $text
      while true:
        let at = pending.find('\n')
        if at < 0: break
        var line = pending[0 ..< at]
        pending = pending[at + 1 .. ^1]
        if line.endsWith('\r'): line.setLen(line.len - 1)
        onLine(line),
    proc(error: cstring) = ending($error))

proc newNodeHarborFollower*(baseUrl: string; post: HostPost;
                            auth = HarborAuth(kind: akNone); after = "";
                            readTimeoutMs = 30_000; minBackoffMs = 250;
                            maxBackoffMs = 30_000): NodeHarborFollower =
  ## A follower of the server at `baseUrl`, posting to `post`; it opens the
  ## lifecycle feed now. `after` resumes the feed from a cursor a previous
  ## follower read ("" for none). `readTimeoutMs` is how long the feed may
  ## stay silent before the follower reconnects.
  result = NodeHarborFollower(
    client: newHarborClient(baseUrl, noTransport(), auth), post: post,
    readTimeoutMs: max(1, readTimeoutMs),
    minBackoffMs: max(1, minBackoffMs),
    maxBackoffMs: max(max(1, minBackoffMs), maxBackoffMs))
  result.lifecycle = Feed(kind: hsLifecycle, cursor: after,
                          wait: result.minBackoffMs)
  result.connect(result.lifecycle)

proc label*(follower: NodeHarborFollower): string =
  ## The server as a panel names it.
  "live: " & follower.client.baseUrl

proc cursor*(follower: NodeHarborFollower): string =
  ## The cursor of the last frame read: what a later follower passes as
  ## `after` to resume where this one stopped.
  follower.lifecycle.cursor

proc connections*(follower: NodeHarborFollower): int =
  ## The lifecycle feed's connections opened so far.
  follower.lifecycle.connections

proc closed*(follower: NodeHarborFollower): bool = follower.closed

proc load*(follower: NodeHarborFollower; loadId: int; pageSize = 200) =
  ## Reads the newest `pageSize` sessions (at most 200, the server's page)
  ## and posts the answer as an `hmFleet` message carrying `loadId`.
  if follower.closed: return
  let request = follower.client.listSessionsRequest(
    SessionListQuery(page: 1, perPage: clamp(pageSize, 1, 200)))
  let (names, values) = request.headerArrays
  let target = follower
  nodeFetchText("GET", cstring request.url, names, values, "",
    proc(status: int; body, error: cstring) =
      var message = HostMessage(kind: hmFleet, loadId: loadId)
      if status == 0:
        message.text = "Harbor session list failed: " & $error
      else:
        try:
          let page = sessionListPageOf(HttpResponse(status: status, body: $body))
          var list = newJArray()
          for item in page.items: list.add item
          message.ok = true
          message.text = $(%*{"items": list, "total": page.total})
        except HarborError as failure:
          message.text = failure.msg
      target.send message)

proc followInbox*(follower: NodeHarborFollower) =
  ## Follows the inbox stream from now until `close` (the first call; later
  ## ones do nothing).
  if follower.closed or not follower.inbox.isNil: return
  follower.inbox = Feed(kind: hsInbox, wait: follower.minBackoffMs)
  follower.connect(follower.inbox)

proc inboxConnections*(follower: NodeHarborFollower): int =
  ## The inbox stream's connections opened so far (0 before `followInbox`).
  if follower.inbox.isNil: 0 else: follower.inbox.connections

proc readInbox*(follower: NodeHarborFollower; loadId: int; cursorName: string) =
  ## Reads the inbox with the cursor and posts the answer as an
  ## `hmInboxRead` carrying `loadId`.
  if follower.closed: return
  var request: HttpRequest
  try:
    request = follower.client.inboxRequest(InboxQuery(cursor: cursorName))
  except HarborError as refused:
    follower.send HostMessage(kind: hmInboxRead, loadId: loadId, text: refused.msg)
    return
  let (names, values) = request.headerArrays
  let target = follower
  nodeFetchText("GET", cstring request.url, names, values, "",
    proc(status: int; body, error: cstring) =
      var message = HostMessage(kind: hmInboxRead, loadId: loadId)
      if status == 0:
        message.text = "Harbor inbox read failed: " & $error
      else:
        try:
          message.text = $inboxOf(HttpResponse(status: status, body: $body))
          message.ok = true
        except HarborError as failure:
          message.text = failure.msg
      target.send message)

proc sendNextPost(follower: NodeHarborFollower) =
  ## Sends the oldest waiting press, if none is in flight.
  if follower.closed or follower.posting or follower.posts.len == 0: return
  let job = follower.posts[0]
  follower.posts.delete(0)
  var request: HttpRequest
  try:
    request = follower.client.moveInboxCursorRequest(job.name, job.move)
  except HarborError as refused:
    follower.send HostMessage(kind: hmCursorAnswer, loadId: job.id, text: refused.msg)
    follower.sendNextPost()
    return
  follower.posting = true
  let (names, values) = request.headerArrays
  let target = follower
  nodeFetchText("POST", cstring request.url, names, values, cstring request.body,
    proc(status: int; body, error: cstring) =
      target.posting = false
      var message = HostMessage(kind: hmCursorAnswer, loadId: job.id)
      if status == 0:
        message.text = "Harbor inbox cursor " & $job.move.direction &
          " failed: " & $error
      else:
        try:
          message.text = $cursorAnswerOf(HttpResponse(status: status, body: $body),
                                         job.move.direction)
          message.ok = true
        except HarborError as failure:
          message.text = failure.msg
      target.send message
      target.sendNextPost())

proc postCursor*(follower: NodeHarborFollower; postId: int; cursorName: string;
                 post: CursorPost) =
  ## Sends the press after every press asked for before it, and posts the
  ## answer as an `hmCursorAnswer` carrying `postId`.
  if follower.closed: return
  let direction = if post.direction == pdNext: icNext else: icPrev
  follower.posts.add PostJob(id: postId, name: cursorName,
    move: cursorMove(direction, post.expectedVersion, post.landedOn))
  follower.sendNextPost()

proc stop(feed: Feed) =
  if feed.isNil: return
  if not feed.timer.isNil:
    nodeClearTimeout(feed.timer)
    feed.timer = nil
  if not feed.stream.isNil:
    nodeStop(feed.stream)
    feed.stream = nil

proc close*(follower: NodeHarborFollower) =
  ## Stops following: the feeds are aborted, no reconnect is made, waiting
  ## loads and presses are dropped, and nothing is posted after it returns.
  if follower.closed: return
  follower.closed = true
  follower.posts = @[]
  follower.lifecycle.stop()
  follower.inbox.stop()
