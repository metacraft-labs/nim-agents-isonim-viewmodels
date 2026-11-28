## The data source of a window whose host follows the Agent Harbor server for
## it.
##
## In a desktop app the main process follows the server and forwards what it
## reads to each window (manager decision D92): the window never connects to
## the server and never holds its key, and the app keeps one connection
## however many windows it has. This source is the window's half. It serves
## the fleet and its lifecycle, as the native `LiveDataSource` does:
##
## - `loadFleet` asks the host for the newest page (`FleetRequest`, with a
##   load id and the page size) and answers when the host's `hmFleet`
##   message for that id is delivered. A refused or unreadable listing
##   answers an error, never an empty fleet.
## - `subscribeFleetFrames` delivers each `hmFrame` of the lifecycle stream
##   as a lifecycle `FleetFrame`.
## - `subscribeResets` delivers a `StreamReset` when a frame is `resync`: the
##   server could not replay from the host's cursor, so what a subscriber
##   folded may be stale and it loads again.
##
## And the operator's inbox and its cursor (CTF-M7), when the host gives the
## source its `InboxRequests`:
##
## - `loadInboxRead` asks the host to read the inbox with the cursor, and
##   answers when the host's `hmInboxRead` for that id is delivered.
## - `postInboxCursor` asks the host to send the press, and answers on its
##   `hmCursorAnswer`. The host sends the posts in the order it was asked.
## - `subscribeInboxNotices` asks the host to follow the inbox stream (once,
##   with the first subscriber) and delivers each of its frames as an
##   `InboxNotice`; an `hmStreamGone` says the server does not serve it.
## - `tick`, called on the window's own timer, delivers the notice that the
##   next item's warmth changed when its time comes (`nextChangeAt`), as
##   `LiveDataSource.pump` does.
##
## Without them the inbox answers what the base source answers.
##
## The host hands each message it receives to `deliver`, on the window's
## thread (its IPC handler), so a callback is never called from anywhere
## else, and never inside the `loadFleet` call. The host's half on Node is
## `node_follower.nim`; the messages are `host_messages.nim`.
##
## What `deliver` does with each message mirrors `LiveDataSource.pump`, kept
## separate while `live_source.nim` is being extended with the inbox stream
## (CTF-M7); the two are to share one delivery once that lands.
##
## Pure: native and JavaScript.

import std/[json, tables, times]
import nim_agents/agent_harbor/[fleet_records, fleet_fold, inbox_cursor]
import ./data_source
import ./host_messages

export host_messages

type
  FleetRequest* = proc(loadId, pageSize: int) {.closure.}
    ## Asks the host for the newest `pageSize` sessions; the host answers
    ## with an `hmFleet` message carrying `loadId`.

  InboxRequests* = object
    ## What the source asks of its host for the inbox; nil members leave the
    ## inbox to the base source.
    read*: proc(loadId: int; cursorName: string) {.closure.}
      ## Read `GET /api/v1/inbox?cursor=<cursorName>`; answer with an
      ## `hmInboxRead` carrying `loadId`.
    post*: proc(postId: int; cursorName: string; post: CursorPost) {.closure.}
      ## Send the press, after every press asked for before it; answer with
      ## an `hmCursorAnswer` carrying `postId`.
    follow*: proc() {.closure.}
      ## Follow `GET /api/v1/inbox/events`, posting its frames on `hsInbox`.

  StreamState = object
    connected: bool
    error: string
    connections: int
    cursor: string

  HostFedDataSource* = ref object of AgentHarborDataSource
    request: FleetRequest
    inbox: InboxRequests
    following: bool
    states: array[HostStream, StreamState]
    pendingLoads: Table[int, FleetCallback]
    nextLoad: int
    pageSize: int
    frameSubscribers: Subscribers[FleetFrame]
    resetSubscribers: Subscribers[StreamReset]
    noticeSubscribers: Subscribers[InboxNotice]
    pendingReads: Table[int, InboxReadCallback]
    pendingPosts: Table[int, CursorAnswerCallback]
    nextInboxChangeMs: int64
      ## When the next item's warmth changes (0 for none known).
    closed: bool

proc nowMs(): int64 = int64(epochTime() * 1000)

proc newHostFedDataSource*(request: FleetRequest; label = "host";
                           fleetPageSize = 200;
                           inbox = InboxRequests()): HostFedDataSource =
  ## A source the host feeds through `deliver`. `label` names the server in
  ## a panel's chrome (the host knows it: "live: <server>"); `fleetPageSize`
  ## is how many of the newest sessions a load asks for (the server's
  ## maximum page is 200). `inbox` is what it asks of the host for the
  ## inbox (CTF-M7); left empty, the inbox is the base source's.
  HostFedDataSource(label: label, request: request, inbox: inbox,
    pendingLoads: initTable[int, FleetCallback](),
    pendingReads: initTable[int, InboxReadCallback](),
    pendingPosts: initTable[int, CursorAnswerCallback](),
    pageSize: clamp(fleetPageSize, 1, 200))

proc connected*(source: HostFedDataSource; stream = hsLifecycle): bool =
  ## True while the host's current connection has delivered a frame.
  source.states[stream].connected

proc lastError*(source: HostFedDataSource; stream = hsLifecycle): string =
  ## Why the host's last connection ended ("" while connected).
  source.states[stream].error

proc connections*(source: HostFedDataSource; stream = hsLifecycle): int =
  ## The connections the host has opened so far, delivered.
  source.states[stream].connections

proc cursor*(source: HostFedDataSource; stream = hsLifecycle): string =
  ## The cursor of the last frame delivered.
  source.states[stream].cursor

proc closed*(source: HostFedDataSource): bool = source.closed

proc deliverLifecycleFrame(source: HostFedDataSource; message: HostMessage) =
  let frame = lifecycleFrameOf(message.event, message.data, message.id)
  if frame.cursor.len > 0: source.states[hsLifecycle].cursor = frame.cursor
  let at = nowMs()
  discard source.frameSubscribers.broadcast(
    success(lifecycleFrame(frame, if frame.atMs > 0: frame.atMs else: at)))
  if frame.event == "resync":
    discard source.resetSubscribers.broadcast(success(StreamReset(atMs: at,
      reason: "the server could not replay the feed (" & frame.reason & ")")))

proc deliverInboxFrame(source: HostFedDataSource; message: HostMessage) =
  let notice = inboxNoticeOf(message.event, message.data, message.id)
  if message.id.len > 0: source.states[hsInbox].cursor = message.id
  if notice.nextChangeAtMs > 0: source.nextInboxChangeMs = notice.nextChangeAtMs
  discard source.noticeSubscribers.broadcast(success(notice))

proc deliver*(source: HostFedDataSource; message: HostMessage): bool =
  ## Delivers one message from the host: frames and resets to the
  ## subscribers, a listing to the load waiting for it. False when it
  ## delivered nothing: the source is closed, or the listing answers no load
  ## this source is waiting for.
  if source.closed: return false
  case message.kind
  of hmConnecting:
    inc source.states[message.stream].connections
  of hmConnected:
    source.states[message.stream].connected = true
    source.states[message.stream].error = ""
  of hmDisconnected:
    source.states[message.stream].connected = false
    source.states[message.stream].error = message.text
  of hmFrame:
    case message.stream
    of hsLifecycle: source.deliverLifecycleFrame(message)
    of hsInbox: source.deliverInboxFrame(message)
  of hmStreamGone:
    source.states[message.stream].connected = false
    source.states[message.stream].error = message.text
  of hmInboxRead:
    var done: InboxReadCallback
    if not source.pendingReads.pop(message.loadId, done): return false
    done(inboxReadResult(message.ok, message.text))
  of hmCursorAnswer:
    var done: CursorAnswerCallback
    if not source.pendingPosts.pop(message.loadId, done): return false
    done(cursorAnswerResult(message.ok, message.text))
  of hmFleet:
    var done: FleetCallback
    if not source.pendingLoads.pop(message.loadId, done): return false
    if not message.ok:
      done(failure[FleetSnapshot](message.text))
    else:
      var node: JsonNode
      var unreadable = ""
      try:
        node = parseJson(message.text)
      except:
        # A bare `except`: on the JavaScript backend `parseJson` throws the
        # engine's own `SyntaxError`, which no Nim exception type catches.
        unreadable = "the body is not JSON"
      if unreadable.len > 0:
        done(failure[FleetSnapshot]("unreadable session list: " & unreadable))
      else:
        try:
          done(success(fleetSnapshotFromJson(node, nowMs(), source.label)))
        except CatchableError as error:
          done(failure[FleetSnapshot]("unreadable session list: " & error.msg))
  true

proc close*(source: HostFedDataSource) =
  ## Stops the source: nothing is delivered after it returns, waiting loads
  ## are never answered, and nothing more is asked of the host.
  if source.closed: return
  source.closed = true
  source.pendingLoads.clear()
  source.pendingReads.clear()
  source.pendingPosts.clear()
  source.frameSubscribers = Subscribers[FleetFrame]()
  source.resetSubscribers = Subscribers[StreamReset]()
  source.noticeSubscribers = Subscribers[InboxNotice]()

method loadFleet*(source: HostFedDataSource; done: FleetCallback) =
  ## Asks the host for the newest page; `done` is called from `deliver`.
  if source.closed:
    done(failure[FleetSnapshot]("the host-fed source is closed"))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingLoads[id] = done
  source.request(id, source.pageSize)

method subscribeFleetFrames*(source: HostFedDataSource;
    callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] =
  source.frameSubscribers.subscribe(callback)

method subscribeResets*(source: HostFedDataSource;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  source.resetSubscribers.subscribe(callback)

proc tick*(source: HostFedDataSource; nowMs = nowMs()): bool =
  ## On the window's own timer: when the next item's warmth changes, a
  ## `changed` notice of the source's own, so the subscribers read the inbox
  ## again (`LiveDataSource.pump` does the same). True when it delivered one.
  if source.closed or source.nextInboxChangeMs <= 0 or
      nowMs < source.nextInboxChangeMs:
    return false
  source.nextInboxChangeMs = 0
  discard source.noticeSubscribers.broadcast(success(InboxNotice(kind: inChanged,
    reasons: @["nextChangeAt"])))
  true

method loadInboxRead*(source: HostFedDataSource; cursorName: string;
                      done: InboxReadCallback) =
  ## Asks the host to read the inbox with the cursor; `done` is called from
  ## `deliver`. With no host request, the base source's answer.
  if source.inbox.read.isNil:
    procCall loadInboxRead(AgentHarborDataSource(source), cursorName, done)
    return
  if source.closed:
    done(failure[InboxRead]("the host-fed source is closed"))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingReads[id] = done
  source.inbox.read(id, cursorName)

method postInboxCursor*(source: HostFedDataSource; name: string;
                        post: CursorPost; done: CursorAnswerCallback) =
  ## Asks the host to send the press (after every press before it); `done`
  ## is called from `deliver`. With no host request, the base source's.
  if source.inbox.post.isNil:
    procCall postInboxCursor(AgentHarborDataSource(source), name, post, done)
    return
  if source.closed:
    done(failure[CursorAnswer]("the host-fed source is closed"))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingPosts[id] = done
  source.inbox.post(id, name, post)

method subscribeInboxNotices*(source: HostFedDataSource;
    callback: FeedCallback[InboxNotice]): Subscription[InboxNotice] =
  ## Asks the host to follow the inbox stream with the first subscriber.
  if source.inbox.follow.isNil:
    return procCall subscribeInboxNotices(AgentHarborDataSource(source), callback)
  if not source.following and not source.closed:
    source.following = true
    source.inbox.follow()
  source.noticeSubscribers.subscribe(callback)
