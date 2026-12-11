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
## And one session's activity (CTF-M3), for a window's opened Agent Harbor
## tab, as the native `LiveDataSource`'s session worker reads it:
##
## - `followSession` follows one session for one of a window's follows,
##   posting on `hsSession` with the session and the follow in every
##   message. First the history's count (`hmSessionCount`, from
##   `GET /api/v1/sessions/{id}/events/history?limit=1`). A session in a
##   final state (its report, `GET /api/v1/sessions/{id}`) is read once from
##   its history, a page at a time, and not followed live (`hmSessionDone`);
##   if the pages do not add up to the count, the stream's replay is read
##   once instead. Any other session is followed live from
##   `GET /api/v1/sessions/{id}/events`, which replays the session first.
## - A reconnect cannot resume after the last event read (Agent Harbor's
##   session stream gives its live frames no id, and replays a session in
##   another order than it sent it live), so it reads the count again.
##   Unchanged: the replay holds exactly the events read, which are skipped,
##   with no reset. Changed: `hmSessionAgain`, and the session is read again
##   from its start.
## - `unfollowSession` stops that follow; nothing more of it is posted.
##
## And the operator's actions (CTF-M13): `sendAction` sends a window's
## `HostActionRequest` (built by its `HostFedDataSource` with no key) with
## the follower's server and credentials and the action's request id as
## its `Idempotency-Key`, and posts `hmActionAnswer` with its id
## (`unconfirmed` when no answer came within `actionTimeoutMs`, or the
## answer was a 5xx; a refusal when the request never left).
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
import ./session_follows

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

  SessionFeed = ref object
    ## One follow of one session, and its reconnection state.
    id: string
    follow: int
    posted: int           ## the frames posted (or the window holds)
    lastCount: int        ## the count read last: what an unchanged session
                          ## still answers (not compared with `posted`: the
                          ## stream and the history count events differently)
    again: bool           ## the next connection reads the count first
    wait: int
    connections: int
    stream: JsObjectRef
    timer: JsObjectRef
    stopped: bool

  PostJob = object
    id: int
    name: string
    move: InboxCursorMove

  NodeHarborFollower* = ref object
    client: HarborClient
    post: HostPost
    readTimeoutMs, minBackoffMs, maxBackoffMs: int
    actionTimeoutMs: int
      ## How long an action waits for its answer before it is posted
      ## `unconfirmed` (`sendAction`).
    lifecycle: Feed
    inbox: Feed           ## nil until `followInbox`
    posts: seq[PostJob]   ## presses waiting for the one in flight
    posting: bool
    sessions: seq[SessionFeed]
    followEnded: bool     ## follow a session in a final state live too
    finalSettleMs: int
      ## How long after a final session's newest event its stream stays
      ## open for the events still written then (`DefaultFinalSettleMs`).
    closed: bool

  JsObjectRef = ref object  ## an opaque JavaScript object

# ---------------------------------------------------------------------------
# Node bindings: the three things the follower asks of Node
# ---------------------------------------------------------------------------

proc nodeFetchText(httpMethod, url: cstring; names, values: seq[cstring];
    body: cstring; done: proc(status: int; body, error: cstring);
    timeoutMs = 0) {.importjs: """
  ((httpMethod, url, names, values, body, done, timeoutMs) => {
    const headers = {};
    names.forEach((n, i) => { headers[n] = values[i]; });
    const init = {method: httpMethod, headers};
    if (httpMethod !== 'GET' && body.length > 0) init.body = body;
    if (timeoutMs > 0) init.signal = AbortSignal.timeout(timeoutMs);
    fetch(url, init)
      .then(r => r.text().then(text => done(r.status, text, '')))
      .catch(e => done(0, '', (e && e.name === 'TimeoutError')
        ? 'no answer within ' + Math.ceil(timeoutMs / 1000) + ' s'
        : String((e && e.message) || e)));
  })(#, #, #, #, #, #, #)""".}
  ## Send the request and call `done` once: the status and body, or status 0
  ## and why the request failed (no answer within `timeoutMs`, when it is
  ## more than 0).

proc nodeFetchWrite(httpMethod, url: cstring; names, values: seq[cstring];
    body: cstring; done: proc(status: int; body, error: cstring; sent: bool);
    timeoutMs: int) {.importjs: """
  ((httpMethod, url, names, values, body, done, timeoutMs) => {
    const headers = {};
    names.forEach((n, i) => { headers[n] = values[i]; });
    const init = {method: httpMethod, headers};
    if (body.length > 0) init.body = body;
    if (timeoutMs > 0) init.signal = AbortSignal.timeout(timeoutMs);
    fetch(url, init)
      .then(r => r.text().then(text => done(r.status, text, '', true)))
      .catch(e => {
        if (e && e.name === 'TimeoutError') {
          done(0, '', 'no answer within ' + Math.ceil(timeoutMs / 1000) + ' s', true);
          return;
        }
        const c = (e && e.cause) || {};
        const unsent = c.syscall === 'getaddrinfo' || c.syscall === 'connect' ||
          ['ECONNREFUSED', 'EHOSTUNREACH', 'ENETUNREACH', 'ENOTFOUND',
           'EAI_AGAIN', 'UND_ERR_CONNECT_TIMEOUT'].includes(c.code);
        const why = c.message || (Array.isArray(c.errors) &&
          c.errors.map(x => x && x.message).filter(Boolean).join('; ')) ||
          String((e && e.message) || e);
        done(0, '', why, !unsent);
      });
  })(#, #, #, #, #, #, #)""".}
  ## A write: as `nodeFetchText`, and `done` also says whether the request
  ## may have left. It did not (`sent` false) when the name lookup or the
  ## connection failed (the error's cause names `getaddrinfo` or `connect`,
  ## or a code only those give); it may have after any other failure. The
  ## reason is the cause's own (`connect ECONNREFUSED 127.0.0.1:4000`), not
  ## `fetch`'s `fetch failed`.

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
proc jsDateNow(): float {.importjs: "Date.now()".}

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

proc followSse(request: HttpRequest; stallMs: int;
               onRefused: proc(status: int; body: string);
               onFrame: proc(frame: SseFrame): bool;
               onEnd: proc(why: string)): JsObjectRef =
  ## Opens `request` as an event stream and hands each frame to `onFrame`
  ## until it returns false (the stream is stopped then, and `onEnd` is not
  ## called). A refusal calls `onRefused` once; the end of the stream, a
  ## failure or `stallMs` without a byte calls `onEnd` once, with why.
  let (names, values) = request.headerArrays
  var reader = initSseReader()
  var frame: SseFrame
  var pending = ""
  var stopped = false
  var controller: JsObjectRef
  controller = nodeFollowStream(cstring request.url, names, values, stallMs,
    proc(status: int; body: cstring) =
      if not stopped: onRefused(status, $body),
    proc(text: cstring) =
      if stopped: return
      pending.add $text
      while not stopped:
        let at = pending.find('\n')
        if at < 0: break
        var line = pending[0 ..< at]
        pending = pending[at + 1 .. ^1]
        if line.endsWith('\r'): line.setLen(line.len - 1)
        if reader.feedLine(line, frame):
          let keep = onFrame(frame)
          frame = SseFrame()
          if not keep:
            stopped = true
            if not controller.isNil: nodeStop(controller),
    proc(error: cstring) =
      if not stopped: onEnd($error))
  controller

proc connect(follower: NodeHarborFollower; feed: Feed) =
  if follower.closed or feed.gone: return
  inc feed.connections
  follower.send HostMessage(kind: hmConnecting, stream: feed.kind)
  let request = case feed.kind
    of hsLifecycle: follower.client.lifecycleRequest(feed.cursor)
    of hsInbox: follower.client.inboxEventsRequest(lastEventId = feed.cursor)
    of hsSession: return    # each session has its own feed (`SessionFeed`)
  let target = follower
  var delivered = false
  var ended = false
  proc ending(why: string) =
    if ended or target.closed: return
    ended = true
    feed.stream = nil
    target.send HostMessage(kind: hmDisconnected, stream: feed.kind, text: why)
    target.scheduleReconnect(feed, delivered)
  feed.stream = followSse(request, follower.readTimeoutMs,
    proc(status: int; body: string) =
      if feed.kind == hsInbox and status == 404:
        # A server without the inbox stream: said once, never asked again.
        ended = true
        feed.stream = nil
        feed.gone = true
        target.send HostMessage(kind: hmStreamGone, stream: hsInbox,
          text: "the server does not serve the inbox stream (HTTP 404): " & body)
        return
      let what = if feed.kind == hsInbox: "Harbor inbox stream"
                 else: "Harbor session lifecycle feed"
      ending(what & " failed (HTTP " & $status & "): " & body),
    proc(frame: SseFrame): bool =
      if target.closed: return false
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
      of hsSession: discard
      target.send HostMessage(kind: hmFrame, stream: feed.kind,
        event: frame.event, data: frame.data, id: frame.id)
      true,
    proc(why: string) = ending(why))

proc newNodeHarborFollower*(baseUrl: string; post: HostPost;
                            auth = HarborAuth(kind: akNone); after = "";
                            readTimeoutMs = 30_000; minBackoffMs = 250;
                            maxBackoffMs = 30_000;
                            followEnded = false;
                            finalSettleMs = DefaultFinalSettleMs;
                            actionTimeoutMs = 30_000): NodeHarborFollower =
  ## A follower of the server at `baseUrl`, posting to `post`; it opens the
  ## lifecycle feed now. `after` resumes the feed from a cursor a previous
  ## follower read ("" for none). `readTimeoutMs` is how long the feed may
  ## stay silent before the follower reconnects. `followEnded` follows a
  ## session in a final state live too, as any other (a test exercising the
  ## session stream's reconnects on a session that has ended).
  ## `actionTimeoutMs` is how long an action waits for its answer before
  ## it is answered unconfirmed.
  result = NodeHarborFollower(followEnded: followEnded,
    finalSettleMs: max(0, finalSettleMs),
    client: newHarborClient(baseUrl, noTransport(), auth), post: post,
    readTimeoutMs: max(1, readTimeoutMs),
    actionTimeoutMs: max(1, actionTimeoutMs),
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

# ---------------------------------------------------------------------------
# The operator's actions
# ---------------------------------------------------------------------------

proc sendAction*(follower: NodeHarborFollower; request: HostActionRequest) =
  ## Sends a window's action request to the server with the follower's
  ## credentials, and its request id as the `Idempotency-Key` header, and
  ## posts the answer as an `hmActionAnswer` carrying `request.id`. Each
  ## action goes at once, never behind another, so a stop does not wait for
  ## the instruction it may be stopping. A refusal, a 4xx or an
  ## `accepted: false` answer alike, is posted as one (`actionOutcomeOf`),
  ## `missing` for a 404, and so is a request that never left (the name
  ## lookup or the connection failed: `was not sent`). No answer -- the
  ## connection failed after the request was sent, none came within
  ## `actionTimeoutMs`, or one nobody can read -- or a 5xx
  ## (`unconfirmedStatus`) is posted `unconfirmed`: the server may have
  ## applied it. A request the host must not send (`checkActionRequest`) is
  ## refused unsent.
  if follower.closed: return
  try:
    checkActionRequest(request)
  except ValueError as refused:
    follower.send HostMessage(kind: hmActionAnswer, loadId: request.id,
      text: "the " & request.what & " was not sent: " & refused.msg)
    return
  var headers = @[header("Accept", "application/json")] &
    follower.client.auth.authHeaders()
  if request.body.len > 0:
    headers.add header("Content-Type", "application/json; charset=utf-8")
  if request.idempotencyKey.len > 0:
    headers.add header("Idempotency-Key", request.idempotencyKey)
  let carried = newRequest(hmGet, follower.client.baseUrl & request.path,
    request.body, headers)
  let (names, values) = carried.headerArrays
  let target = follower
  let answered = proc(status: int; body, error: cstring; sent: bool) =
    var message = HostMessage(kind: hmActionAnswer, loadId: request.id)
    if status == 0 and not sent:
      # Not applied: a refusal, never unconfirmed.
      message.text = "the " & request.what & " was not sent: " & $error
    elif status == 0:
      message.text = "the " & request.what & " was not answered: " & $error
      message.unconfirmed = true
    else:
      try:
        message.text = actionReceiptWords(actionOutcomeOf(
          HttpResponse(status: status, body: $body), request.what))
        message.ok = true
      except HarborActionRefused as refused:
        if unconfirmedStatus(refused.status):
          # A 5xx does not say whether the write was applied.
          message.text = unconfirmedWords(request.what, refused.status,
                                          refused.reason, refused.detail)
          message.unconfirmed = true
        else:
          message.text = refused.msg
          message.missing = refused.status == 404
      except HarborError as failure:
        # A 2xx answer nobody can read: applied, perhaps; not confirmed.
        message.text = failure.msg
        message.unconfirmed = true
    target.send message
  nodeFetchWrite(cstring request.httpMethod, cstring carried.url, names, values,
    cstring request.body, answered, follower.actionTimeoutMs)

# ---------------------------------------------------------------------------
# One session's activity
# ---------------------------------------------------------------------------

proc sendSession(follower: NodeHarborFollower; feed: SessionFeed;
                 message: HostMessage) =
  ## Posts one message of the follow, unless it was stopped.
  if feed.stopped or follower.closed: return
  var message = message
  message.stream = hsSession
  message.session = feed.id
  message.follow = feed.follow
  follower.post(message)

proc readCount(follower: NodeHarborFollower; feed: SessionFeed;
               done: proc(ok, missing: bool; text: string)) =
  ## The session's history count (`text`), or why it cannot be read.
  let request = follower.client.eventHistoryRequest(feed.id, limit = 1)
  let (names, values) = request.headerArrays
  nodeFetchText("GET", cstring request.url, names, values, "",
    proc(status: int; body, error: cstring) =
      if feed.stopped or follower.closed: return
      if status == 0:
        done(false, false, "Harbor session event history failed: " & $error)
        return
      try:
        let page = eventHistoryJsonOf(HttpResponse(status: status, body: $body))
        done(true, false, $page{"total_count"}.getInt(0))
      except HarborError as failure:
        done(false, "(HTTP 404)" in failure.msg, failure.msg))

proc readStatus(follower: NodeHarborFollower; feed: SessionFeed;
                done: proc(status: string)) =
  ## The session's status ("" when it cannot be read).
  let request = follower.client.sessionReportRequest(feed.id)
  let (names, values) = request.headerArrays
  nodeFetchText("GET", cstring request.url, names, values, "",
    proc(status: int; body, error: cstring) =
      if feed.stopped or follower.closed: return
      var said = ""
      if status != 0:
        try: said = taskReportOf(feed.id, HttpResponse(status: status, body: $body)).status
        except HarborError: said = ""
      done(said))

proc readHistory(follower: NodeHarborFollower; feed: SessionFeed; total: int;
                 done: proc(complete: bool; events: seq[string])) =
  ## Every event of the session's history, oldest first, as JSON text, read
  ## page by page (200, newest first), as the native source reads it: a page
  ## after the first asks for the events up to and including the previous
  ## page's oldest millisecond and drops the ones it already has at that
  ## millisecond, so events sharing a boundary millisecond are neither lost
  ## nor doubled. `complete` is false when the events read are not the
  ## history's `total_count` as its first page gave it, or that is less than
  ## `total`, the count read before: a history that grew since (a server
  ## still writing a final session's last events) is read whole.
  var newestFirst: seq[string]
  var pageTotal = -1
  var before = 0'i64
  var boundary: seq[string]
  let target = follower
  proc finish(read: bool) =
    var events: seq[string]
    for i in countdown(newestFirst.high, 0): events.add newestFirst[i]
    done(read and pageTotal >= total and newestFirst.len == max(pageTotal, 0),
         events)
  proc page() =
    let request = target.client.eventHistoryRequest(feed.id, limit = 200,
      before = (if before > 0: before + 1 else: 0'i64))
    let (names, values) = request.headerArrays
    nodeFetchText("GET", cstring request.url, names, values, "",
      proc(status: int; body, error: cstring) =
        if feed.stopped or target.closed: return
        var answer: JsonNode
        try:
          if status == 0: raise newException(HarborError, $error)
          answer = eventHistoryJsonOf(HttpResponse(status: status, body: $body))
        except HarborError:
          finish(false)
          return
        if pageTotal < 0: pageTotal = answer{"total_count"}.getInt(-1)
        let events = answer{"events"}
        if events.len == 0:
          finish(true)
          return
        var oldest = high(int64)
        var atOldest: seq[string]
        var added = 0
        for event in events:
          let text = $event
          let at = event{"timestamp"}.getBiggestInt(0).int64
          if before > 0 and at == before and text in boundary: continue
          newestFirst.add text
          inc added
          if at < oldest:
            oldest = at
            atOldest = @[text]
          elif at == oldest:
            atOldest.add text
        if not answer{"has_more"}.getBool(false) or added == 0:
          finish(true)
          return
        if oldest == before: boundary.add atOldest
        else: boundary = atOldest
        before = oldest
        page())
  page()

proc connectSession(follower: NodeHarborFollower; feed: SessionFeed)

proc scheduleSession(follower: NodeHarborFollower; feed: SessionFeed;
                     delivered: bool) =
  if follower.closed or feed.stopped: return
  if delivered: feed.wait = follower.minBackoffMs
  let wait = feed.wait
  if not delivered:
    feed.wait = min(feed.wait * 2, follower.maxBackoffMs)
  let target = follower
  feed.timer = nodeSetTimeout(wait, proc() =
    feed.timer = nil
    target.connectSession(feed))

proc openSession(follower: NodeHarborFollower; feed: SessionFeed; skip: int) =
  ## One connection of the session's stream, skipping its first `skip`
  ## frames (the events the window already holds).
  inc feed.connections
  follower.sendSession(feed, HostMessage(kind: hmConnecting))
  let target = follower
  var delivered = false
  var seen = 0
  var ended = false
  proc ending(why: string) =
    if ended or feed.stopped or target.closed: return
    ended = true
    feed.stream = nil
    target.sendSession(feed, HostMessage(kind: hmDisconnected, text: why))
    target.scheduleSession(feed, delivered)
  feed.stream = followSse(follower.client.sessionEventsRequest(feed.id),
    follower.readTimeoutMs,
    proc(status: int; body: string) =
      ending("Harbor session event stream failed (HTTP " & $status & "): " & body),
    proc(frame: SseFrame): bool =
      if feed.stopped or target.closed: return false
      if not delivered:
        delivered = true
        target.sendSession(feed, HostMessage(kind: hmConnected))
      inc seen
      if seen <= skip: return true
      inc feed.posted
      target.sendSession(feed, HostMessage(kind: hmFrame, event: frame.event,
        data: frame.data, id: frame.id))
      true,
    proc(why: string) = ending(why))

proc connectSession(follower: NodeHarborFollower; feed: SessionFeed) =
  ## The session's next connection: after the first, the count is read
  ## again and decides what the replay holds (the rules in the header).
  if follower.closed or feed.stopped: return
  if not feed.again:
    feed.again = true
    follower.openSession(feed, 0)
    return
  let target = follower
  follower.readCount(feed, proc(ok, missing: bool; text: string) =
    if not ok:
      target.sendSession(feed, HostMessage(kind: hmDisconnected, text: text))
      target.scheduleSession(feed, delivered = false)
      return
    let total = try: max(0, parseInt(text)) except ValueError: 0
    var skip = 0
    if total == feed.lastCount:
      skip = feed.posted        # unchanged: every frame was read
    else:
      target.sendSession(feed, HostMessage(kind: hmSessionAgain, text: text))
      feed.posted = 0
      feed.lastCount = total
    target.openSession(feed, skip))

proc replayOnce(follower: NodeHarborFollower; feed: SessionFeed; total: int;
                status: string) =
  ## A final session whose history did not add up: its stream's replay,
  ## read once, then closed.
  let target = follower
  var finished = false
  proc finish() =
    if finished: return
    finished = true
    feed.stream = nil
    target.sendSession(feed, HostMessage(kind: hmSessionDone, text: status))
  if total == 0:
    finish()
    return
  feed.stream = followSse(follower.client.sessionEventsRequest(feed.id),
    follower.readTimeoutMs,
    proc(status: int; body: string) = finish(),
    proc(frame: SseFrame): bool =
      if feed.stopped or target.closed: return false
      inc feed.posted
      target.sendSession(feed, HostMessage(kind: hmFrame, event: frame.event,
        data: frame.data, id: frame.id))
      if feed.posted >= total:
        finish()
        return false
      true,
    proc(why: string) = finish())

proc nowMs(): int64 = int64(jsDateNow())

proc settleFinal(follower: NodeHarborFollower; feed: SessionFeed;
                 events: seq[string]; status: string) =
  ## A final session's last events, then `hmSessionDone`: the server may
  ## still write some after its terminal status (`ah` 0.6.17 wrote `status:
  ## failed` three times, the last about 96 ms after the first), which a
  ## history read between them missed. Its stream stays open until
  ## `finalSettleMs` after its newest event (`settleUntil`), its replay of
  ## what was read skipped and every event after it posted; then its count
  ## is read again, and what landed since is read from its history. A
  ## session that ended earlier than that opens no stream.
  let target = follower
  proc finish() =
    if feed.stopped or target.closed: return
    target.readCount(feed, proc(ok, missing: bool; text: string) =
      if feed.stopped or target.closed: return
      let total = if ok: (try: parseInt(text) except ValueError: 0) else: 0
      if total <= feed.posted:
        target.sendSession(feed, HostMessage(kind: hmSessionDone, text: status))
        return
      target.readHistory(feed, total, proc(complete: bool; all: seq[string]) =
        if feed.stopped or target.closed: return
        if complete:
          for i in feed.posted ..< all.len:
            target.sendSession(feed, HostMessage(kind: hmFrame, event: "session",
                                                 data: all[i]))
          feed.posted = all.len
        target.sendSession(feed, HostMessage(kind: hmSessionDone, text: status))))
  let until = settleUntil(events, follower.finalSettleMs, nowMs())
  if until <= nowMs():
    finish()
    return
  let read = feed.posted
  var replayed = 0
  var settled = false
  proc settle() =
    ## Closes the stream and reads the count again, once.
    if settled: return
    settled = true
    if not feed.timer.isNil:
      nodeClearTimeout(feed.timer)
      feed.timer = nil
    if not feed.stream.isNil:
      nodeStop(feed.stream)
      feed.stream = nil
    finish()
  feed.timer = nodeSetTimeout(int(until - nowMs()), proc() = settle())
  feed.stream = followSse(follower.client.sessionEventsRequest(feed.id),
    follower.readTimeoutMs,
    proc(status: int; body: string) = settle(),
    proc(frame: SseFrame): bool =
      if feed.stopped or target.closed or settled: return false
      if replayed < read:
        inc replayed      # the replay of an event already posted
        return true
      inc feed.posted
      target.sendSession(feed, HostMessage(kind: hmFrame, event: frame.event,
        data: frame.data, id: frame.id))
      true,
    proc(why: string) = settle())

proc startSession(follower: NodeHarborFollower; feed: SessionFeed) =
  if feed.posted > 0:
    # Followed again, from the events the window holds.
    feed.again = true
    follower.connectSession(feed)
    return
  let target = follower
  follower.readCount(feed, proc(ok, missing: bool; text: string) =
    target.sendSession(feed, HostMessage(kind: hmSessionCount, ok: ok,
      missing: missing, text: text))
    if not ok:
      feed.stopped = true     # the window drops it too
      return
    let total = try: max(0, parseInt(text)) except ValueError: 0
    feed.lastCount = total
    if target.followEnded:
      target.connectSession(feed)
      return
    target.readStatus(feed, proc(status: string) =
      if not status.isFinal:
        target.connectSession(feed)
        return
      target.readHistory(feed, total, proc(complete: bool; events: seq[string]) =
        if not complete:
          target.replayOnce(feed, total, status)
          return
        for data in events:
          target.sendSession(feed, HostMessage(kind: hmFrame, event: "session",
                                               data: data))
        feed.posted = events.len
        target.settleFinal(feed, events, status))))

proc stop(feed: SessionFeed) =
  feed.stopped = true
  if not feed.timer.isNil:
    nodeClearTimeout(feed.timer)
    feed.timer = nil
  if not feed.stream.isNil:
    nodeStop(feed.stream)
    feed.stream = nil

proc unfollowSession*(follower: NodeHarborFollower; sessionId: string;
                      follow: int) =
  ## Stops that follow of the session: nothing more of it is posted.
  var kept: seq[SessionFeed]
  for feed in follower.sessions:
    if feed.id == sessionId and feed.follow == follow: feed.stop()
    else: kept.add feed
  follower.sessions = kept

proc followSession*(follower: NodeHarborFollower; sessionId: string;
                    follow: int; alreadyRead = 0) =
  ## Follows the session for the window's follow `follow`, posting on
  ## `hsSession`. `alreadyRead` is 0 for a new follow; for a session read
  ## once in a final state that left it, the events the window holds.
  if follower.closed: return
  follower.unfollowSession(sessionId, follow)
  let feed = SessionFeed(id: sessionId, follow: follow,
    posted: max(0, alreadyRead), lastCount: max(0, alreadyRead),
    wait: follower.minBackoffMs)
  follower.sessions.add feed
  follower.startSession(feed)

proc sessionConnections*(follower: NodeHarborFollower; sessionId: string): int =
  ## The stream connections the follower opened for session `sessionId`.
  for feed in follower.sessions:
    if feed.id == sessionId: result += feed.connections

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
  for feed in follower.sessions: feed.stop()
  follower.sessions = @[]
