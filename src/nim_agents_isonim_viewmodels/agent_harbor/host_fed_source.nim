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
## And one session's activity (CTF-M3, an opened Agent Harbor tab), when the
## host gives the source its `SessionRequests`, delivered as the native
## `LiveDataSource` delivers it (the bookkeeping is the same module,
## `session_follows.nim`):
##
## - `loadSessionEvents` asks the host to follow the session (once, with
##   the first load; each follow has its own id) and answers when the
##   session's history has been delivered: the host's `hmSessionCount`, then
##   that many events. Every later event is an `ffEvent` frame numbered by
##   its place in the session.
## - `unfollowSession` (and `close`) asks the host to stop that follow; what
##   the follow had sent and the window has not taken yet is dropped by its
##   id, so a session followed again never doubles an event.
## - `hmSessionAgain` resets that session's views only
##   (`subscribeSessionResets`); `hmSessionDone` marks a session read once
##   in a final state, and a lifecycle frame that says it left that state
##   asks the host to follow it live again, from the events held.
## - `sessionConnection` and `subscribeSessionConnection` report each
##   followed session's connection state from the follow's messages, as the
##   native source does (`session_follows.nim`).
##
## Without them a session's events are the base source's.
##
## And the operator's actions (CTF-M13), when the host gives the source its
## `ActionRequest`:
##
## - `submitAction` builds the action's request through nim-agents'
##   `operator_action_requests`, to the route `routeOf` names, with no server
##   and no key (`HostActionRequest`: method, path, body, an id of its own,
##   and the action's request id for the host to send as its
##   `Idempotency-Key`), and asks the host to send it; it answers when the
##   host's `hmActionAnswer` for that id is delivered: a receipt, or a
##   failure with the host's reason (`missing` for a 404, `unconfirmed` when
##   no answer came back or it was a 5xx), never a success for a refusal.
##   An action the window does not send asks nothing and answers a failure
##   naming it on the next `tick` or `deliver`. The receipt keeps the action
##   with its secrets forgotten; a sudo password travels only in the request.
##
## Without it the actions are the base source's.
##
## The host hands each message it receives to `deliver`, on the window's
## thread (its IPC handler), so a callback is never called from anywhere
## else, and never inside the `loadFleet` call. The host's half on Node is
## `node_follower.nim`; the messages are `host_messages.nim`.
##
## What `deliver` does with each message mirrors `LiveDataSource.pump`. A
## session's delivery is shared with it (`session_follows.nim`); the fleet's
## and the inbox's are still written twice, to share one delivery the same
## way.
##
## Pure: native and JavaScript.

import std/[json, tables, times]
import nim_everywhere
import nim_agents/agent_harbor/[fleet_records, fleet_fold, inbox_cursor,
  operator_actions, operator_action_requests]
import ./data_source
import ./host_messages
import ./session_follows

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

  SessionRequests* = object
    ## What the source asks of its host for sessions' activity; nil members
    ## leave a session's events to the base source.
    follow*: proc(sessionId: string; follow, alreadyRead: int) {.closure.}
      ## Follow the session, as the native source's session worker does,
      ## posting on `hsSession` with `follow` in every message. `alreadyRead`
      ## is 0 for a new follow; for a session read once in a final state
      ## that left it, the events the window holds, which the host skips
      ## while the session's count is unchanged.
    unfollow*: proc(sessionId: string; follow: int) {.closure.}
      ## Stop that follow of the session; nothing more of it is delivered.

  ActionRequest* = proc(request: HostActionRequest) {.closure.}
    ## Asks the host to send an action's request; the host answers with an
    ## `hmActionAnswer` carrying `request.id`.

  PendingAction = object
    done: ActionCallback
    action: OperatorAction    ## as kept: its secrets forgotten
    error: string             ## why it was not sent (a refused one)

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
    sessions: SessionRequests
    follows: SessionFollows
      ## What each followed session has read, its loads and its resets.
    followIds: Table[string, int]
      ## Each followed session's current follow, by id.
    nextFollow: int
    actions: ActionRequest
    pendingActions: Table[int, PendingAction]
    refusedActions: seq[PendingAction]
      ## Actions the window does not send, answered on the next `tick` or
      ## `deliver`.
    nextAction: int
    closed: bool

proc nowMs(): int64 = int64(epochTime() * 1000)

proc newHostFedDataSource*(request: FleetRequest; label = "host";
                           fleetPageSize = 200;
                           inbox = InboxRequests();
                           sessions = SessionRequests();
                           actions: ActionRequest = nil): HostFedDataSource =
  ## A source the host feeds through `deliver`. `label` names the server in
  ## a panel's chrome (the host knows it: "live: <server>"); `fleetPageSize`
  ## is how many of the newest sessions a load asks for (the server's
  ## maximum page is 200). `inbox` is what it asks of the host for the
  ## inbox (CTF-M7); left empty, the inbox is the base source's.
  ## `sessions` is what it asks for sessions' activity (CTF-M3); left empty,
  ## a session's events are the base source's. `actions` is how it asks the
  ## host to send the operator's actions (CTF-M13); nil leaves them to the
  ## base source.
  HostFedDataSource(label: label, request: request, inbox: inbox,
    sessions: sessions, actions: actions,
    pendingActions: initTable[int, PendingAction](),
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
  # A session read once in a final state that leaves it is followed again,
  # from the events held (as `LiveDataSource` does).
  if source.closed: return
  let id = frame.sessionId
  if id.len > 0 and frame.status.len > 0 and not frame.status.isFinal and
      source.follows.isRead(id) and source.followIds.hasKey(id):
    source.follows.resumed(id)
    source.sessions.follow(id, source.followIds[id], source.follows.held(id))

proc deliverSession(source: HostFedDataSource; message: HostMessage): bool =
  ## One message of a followed session's follow; false (nothing delivered)
  ## for a session not followed, or a follow that is no longer its own.
  let id = message.session
  if not source.followIds.hasKey(id) or source.followIds[id] != message.follow:
    return false
  case message.kind
  of hmConnecting: source.follows.connecting(id)
  of hmConnected: source.follows.connected(id)
  of hmDisconnected, hmStreamGone: source.follows.disconnected(id, message.text)
  of hmSessionCount:
    let outcome = source.follows.count(id, message.ok, message.missing,
                                       message.text)
    if outcome.dropped:
      # The host's follow stops after a count it cannot read.
      source.followIds.del(id)
      for done in outcome.waiting:
        if source.closed: return
        done(outcome.answer)
  of hmFrame:
    var live: FleetFrame
    if source.follows.frame(id, message.data, live):
      discard source.frameSubscribers.broadcast(success(live))
  of hmSessionAgain: source.follows.again(id, message.text)
  of hmSessionDone: source.follows.done(id)
  of hmFleet, hmInboxRead, hmCursorAnswer, hmActionAnswer: return false
  true

proc answerSessionLoads(source: HostFedDataSource) =
  for (callbacks, history) in source.follows.readyLoads():
    for done in callbacks:
      if source.closed: return
      done(success(history))

proc deliverInboxFrame(source: HostFedDataSource; message: HostMessage) =
  let notice = inboxNoticeOf(message.event, message.data, message.id)
  if message.id.len > 0: source.states[hsInbox].cursor = message.id
  if notice.nextChangeAtMs > 0: source.nextInboxChangeMs = notice.nextChangeAtMs
  discard source.noticeSubscribers.broadcast(success(notice))

proc answerRefusedActions(source: HostFedDataSource) =
  ## The actions the window does not send, refused here rather than inside
  ## `submitAction`.
  let refused = source.refusedActions
  source.refusedActions = @[]
  for pending in refused:
    if source.closed: return
    var answer = failure[ActionReceipt](pending.error)
    answer.value.action = pending.action
    pending.done(answer)

proc deliver*(source: HostFedDataSource; message: HostMessage): bool =
  ## Delivers one message from the host: frames and resets to the
  ## subscribers, a listing to the load waiting for it. False when it
  ## delivered nothing: the source is closed, or the listing answers no load
  ## this source is waiting for.
  if source.closed: return false
  source.answerRefusedActions()
  if source.closed: return false
  if message.stream == hsSession and message.kind notin
      {hmFleet, hmInboxRead, hmCursorAnswer, hmActionAnswer}:
    result = source.deliverSession(message)
    if not source.closed: source.answerSessionLoads()
    return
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
    of hsSession: discard
  of hmSessionCount, hmSessionAgain, hmSessionDone:
    return false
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
  of hmActionAnswer:
    var pending: PendingAction
    if not source.pendingActions.pop(message.loadId, pending): return false
    if message.ok:
      pending.done(success(ActionReceipt(action: pending.action,
        message: message.text)))
    else:
      var answer = failure[ActionReceipt](message.text)
      answer.value.action = pending.action
      answer.missing = message.missing
      answer.unconfirmed = message.unconfirmed
      pending.done(answer)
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
  ## Stops the source: nothing is delivered after it returns, every
  ## subscription it held is ended (each handle reads inactive), as is every
  ## one made after it, waiting loads are never answered, and nothing more
  ## is asked of the host.
  if source.closed: return
  source.closed = true
  source.pendingLoads.clear()
  source.pendingReads.clear()
  source.pendingPosts.clear()
  source.pendingActions.clear()
  source.refusedActions = @[]
  # Ending, not just dropping, the subscriptions: a subscriber's handle then
  # reads inactive, so it can tell a closed source from a quiet one.
  source.frameSubscribers.endAll()
  source.resetSubscribers.endAll()
  source.noticeSubscribers.endAll()
  source.follows.clear()
  var follows: seq[(string, int)]
  for id, follow in source.followIds: follows.add (id, follow)
  source.followIds.clear()
  if not source.sessions.unfollow.isNil:
    for (id, follow) in follows: source.sessions.unfollow(id, follow)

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
  ## The fleet's frames, from `deliver`; once closed, an ended handle.
  if source.closed: return closedSubscription[FleetFrame]()
  source.frameSubscribers.subscribe(callback)

method subscribeResets*(source: HostFedDataSource;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  ## Told when the source starts over; once closed, an ended handle.
  if source.closed: return closedSubscription[StreamReset]()
  source.resetSubscribers.subscribe(callback)

proc tick*(source: HostFedDataSource; nowMs = nowMs()): bool =
  ## On the window's own timer: when the next item's warmth changes, a
  ## `changed` notice of the source's own, so the subscribers read the inbox
  ## again (`LiveDataSource.pump` does the same). True when it delivered one.
  ## It also answers the actions the window refused to send.
  if source.closed: return false
  source.answerRefusedActions()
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
  ## Once closed, an ended handle that answers nothing.
  if source.closed: return closedSubscription[InboxNotice]()
  if source.inbox.follow.isNil:
    return procCall subscribeInboxNotices(AgentHarborDataSource(source), callback)
  if not source.following:
    source.following = true
    source.inbox.follow()
  source.noticeSubscribers.subscribe(callback)

method loadSessionEvents*(source: HostFedDataSource; sessionId: string;
                          done: EventsCallback) =
  ## The session's events, oldest first, once the host has delivered its
  ## history; `done` is called from `deliver`. The first load asks the host
  ## to follow the session (`following`), and its later events arrive as
  ## `ffEvent` frames until `unfollowSession`. With no host requests, the
  ## base source's answer.
  if source.sessions.follow.isNil:
    procCall loadSessionEvents(AgentHarborDataSource(source), sessionId, done)
    return
  if source.closed:
    done(failure[SessionEventHistory]("the host-fed source is closed"))
    return
  if not source.follows.start(sessionId, done): return
  inc source.nextFollow
  source.followIds[sessionId] = source.nextFollow
  source.sessions.follow(sessionId, source.nextFollow, 0)

proc following*(source: HostFedDataSource; sessionId: string): bool =
  ## Whether the source follows session `sessionId` (loaded, and not
  ## unfollowed or found unreadable since).
  source.follows.follows(sessionId)

proc unfollowSession*(source: HostFedDataSource; sessionId: string) =
  ## Asks the host to stop following session `sessionId`: nothing more of it
  ## is delivered, including what the host had sent and the window has not
  ## taken yet. A later load follows it again from its start.
  var follow: int
  if not source.followIds.pop(sessionId, follow): return
  source.follows.stop(sessionId)
  if not source.sessions.unfollow.isNil:
    source.sessions.unfollow(sessionId, follow)

proc sessionConnections*(source: HostFedDataSource; sessionId: string): int =
  ## The stream connections the host opened for session `sessionId`.
  source.follows.connections(sessionId)

proc followedLive*(source: HostFedDataSource; sessionId: string): bool =
  ## Whether session `sessionId` is followed live (not read once in a final
  ## state).
  source.follows.followedLive(sessionId)

method subscribeSessionResets*(source: HostFedDataSource; sessionId: string;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  ## Told when session `sessionId` is read again from its start; once
  ## closed, an ended handle.
  if source.closed: return closedSubscription[StreamReset]()
  source.follows.subscribeResets(sessionId, callback)

method sessionConnection*(source: HostFedDataSource;
                          sessionId: string): SessionConnection =
  ## The state of the host's connection for session `sessionId`'s events,
  ## from the follow's messages (`hmConnecting`, `hmConnected`,
  ## `hmDisconnected`, its count, `hmSessionDone`) and `unfollowSession`;
  ## `scDisconnected` once closed. With no host requests for sessions, the
  ## base source's (`scNone`).
  if source.sessions.follow.isNil:
    return procCall sessionConnection(AgentHarborDataSource(source), sessionId)
  source.follows.connection(sessionId)

method subscribeSessionConnection*(source: HostFedDataSource; sessionId: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] =
  ## Told each time the state of the host's connection for session
  ## `sessionId` changes, from `deliver`, `loadSessionEvents` and
  ## `unfollowSession`; `close` tells each subscriber whose session was in
  ## another state that it is disconnected, and nothing after; once closed,
  ## an ended handle. With no host requests for sessions, the base source's
  ## (never sends).
  if source.closed: return closedSubscription[SessionConnection]()
  if source.sessions.follow.isNil:
    return procCall subscribeSessionConnection(AgentHarborDataSource(source),
                                               sessionId, callback)
  source.follows.subscribeConnection(sessionId, callback)

# ---------------------------------------------------------------------------
# The operator's actions
# ---------------------------------------------------------------------------

method submitAction*(source: HostFedDataSource; action: OperatorAction;
                     done: ActionCallback; idempotencyKey: string) =
  ## Asks the host to send the action under its request id
  ## (`idempotencyKey`, "" for none); `done` is called from `deliver`.
  if source.closed:
    done(failure[ActionReceipt]("the host-fed source is closed"))
    return
  if source.actions.isNil:
    procCall submitAction(AgentHarborDataSource(source), action, done)
    return
  var kept = action
  kept.clearSecrets()
  var request: HttpRequest
  try:
    # The request names the path alone and carries no key: the host adds
    # both. This module never imports the Agent Harbor client.
    request = keylessActionRequest(action)
  except CatchableError as error:
    source.refusedActions.add PendingAction(done: done, action: kept,
      error: error.msg)
    return
  inc source.nextAction
  let id = source.nextAction
  source.pendingActions[id] = PendingAction(done: done, action: kept)
  source.actions(HostActionRequest(id: id, httpMethod: $request.httpMethod,
    path: request.url, body: request.body, what: $action.kind,
    idempotencyKey: idempotencyKey))

method submitAction*(source: HostFedDataSource; action: OperatorAction;
                     done: ActionCallback) =
  ## The same, without a request id.
  source.submitAction(action, done, "")
