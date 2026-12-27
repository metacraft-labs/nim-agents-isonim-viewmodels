## The live data source: the fleet of a real Agent Harbor server, over
## nim-agent-harbor's client (CTF-M3 slice 2).
##
## It serves the fleet and its lifecycle, which is what the session strip
## and the fleet panels read:
##
## - `loadFleet` answers from `GET /api/v1/sessions`: its first page, the
##   newest `fleetPageSize` sessions (200), with the server's `total`, so a
##   view can say it shows the newest N of M. A fleet can hold tens of
##   thousands of ended sessions, and reading every page takes minutes; the
##   sessions that are not ended will be added through the list's `status`
##   filter once the server answers it promptly. A refused or unreadable
##   listing answers an error, never an empty fleet.
## - `subscribeFleetFrames` delivers each frame of
##   `GET /api/v1/session-lifecycle/events` as a lifecycle `FleetFrame`.
## - `subscribeResets` delivers a `StreamReset` whenever the feed answers
##   `resync`: the server could not replay from the source's cursor (or the
##   source had none), so what a subscriber folded may be stale and it loads
##   again. The first connection always starts with one.
## - The inbox and its cursor (CTF-M7): `loadInboxRead` answers from
##   `GET /api/v1/inbox?cursor=<name>`; `postInboxCursor` sends
##   `POST /api/v1/inbox/cursors/{name}/next` or `/prev` on one poster worker,
##   in the order pressed, so a viewmodel never waits on it;
##   `subscribeInboxNotices` delivers each frame of
##   `GET /api/v1/inbox/events` as an `InboxNotice`, and a notice whose
##   `nextChangeAt` passes (an item's time-based warmth changes) as a
##   `changed` notice of its own, so a viewmodel reads the inbox again. The
##   inbox stream starts with its first subscriber; a server that answers it
##   404 has no inbox stream, which the source says (`lastError(skInbox)`)
##   and stops asking for.
## - One session's activity (CTF-M3): `loadSessionEvents` reads the session's
##   `total_count` (`GET /api/v1/sessions/{id}/events/history`) and then
##   follows `GET /api/v1/sessions/{id}/events` from its start, on a worker of
##   the session's own. The stream replays the whole session first: its first
##   `total_count` frames answer the load as the history's `rawEvents`,
##   oldest first, and every later frame is delivered to
##   `subscribeFleetFrames` as an `ffEvent` frame numbered by its place in the
##   session (`total_count` + 1 onwards), so a timeline skips none and doubles
##   none. The source counts frames and does no arithmetic on ids. A session
##   stays followed (`following`) until `unfollowSession`, and a later load of
##   it answers from what was read. When its stream reconnects, the session
##   is read again from its start and a `StreamReset` whose reason holds
##   `SessionStreamResetReason` says so (interim, until the server's session
##   stream can be resumed). A session the server does not know is
##   answered `missing`; a refused history is an error that names it.
##   `sessionConnection` and `subscribeSessionConnection` report each
##   session's connection state from its worker's messages
##   (`session_follows.nim`).
## - The operator's actions (CTF-M13): `submitAction` sends each action to
##   the route `routeOf` names, through nim-agents'
##   `operator_action_requests`, on a worker of its own, so a stop never
##   waits behind the instruction it may be stopping. Every refusal (an
##   error status, or a `200` answer saying `accepted: false`) answers a
##   failure carrying the server's reason, `missing` for a 404, never a
##   success; an action the source does not send answers a failure naming
##   it. The receipt keeps the action with its secrets forgotten.
## - A session's changes (the Changes panel): `loadReviewRecord` reads the
##   session's branch (`GET /api/v1/sessions/{id}/changes`), with the plan
##   not served; `loadChangeDiff` its changes from its start to its head
##   (`/diff`); `loadFileDiff` one file's hunks (`/diff/{path}`), at the head
##   snapshot the diff named; `loadFileContent` one file whole
##   (`/files/content/{path}`). Each is read on a worker of its own through
##   the answer rules of `live_changes.nim`: a capture still running is read
##   again, a 404 is decided with the session check, and each failed read is
##   written to the log (`logFailedReads`).
## - Every other load and subscription answers through the base methods,
##   that the source does not provide it, so nothing renders as empty.
##
## **Threads.** Viewmodels are single-threaded and the feed blocks, so the
## network runs on worker threads and the host delivers on its own thread:
## one stream worker per followed stream for the source's life, and each
## `loadFleet` on a short-lived worker. Workers only read the network and post
## plain messages to a channel; nothing they hold is shared. The host calls
## `pump()` from its UI loop, which drains the channel and calls the
## subscribers and the load callbacks on the host's thread. No callback is
## ever called from a worker, and no load answers inside the load call.
##
## **Reconnecting.** When the feed ends, stalls past `readTimeoutMs` or is
## refused, the feed worker connects again with the last cursor it read, so
## the server replays what was missed and answers `caught_up`; only when the
## server cannot replay does a `resync`, and so a reset, follow. Between
## failed attempts it waits `minBackoffMs`, doubling to `maxBackoffMs`; a
## connection that delivered a frame resets the wait.
##
## **Closing.** `close()` returns at once: it tells the workers to stop and
## ends every subscription (each handle then reads inactive), and nothing is
## delivered after it; a subscription made after it is ended at once. A
## worker inside a blocking read leaves at that read's deadline (the feed's
## `readTimeoutMs`, a load's control deadline); the source keeps it, and its
## channel, until it has, and joins it then.
##
## **Streams.** Each followed stream is a `StreamKind` with its own worker,
## connection state and cursor; its messages carry the kind, and `pump()`
## dispatches on it. The lifecycle feed starts with the source; the inbox's
## starts with its first subscriber.
##
## Native only: the JavaScript front-end is fed by its host.

when defined(js):
  {.error: "the live Agent Harbor data source is native only".}

import std/[atomics, json, os, strutils, tables, times]
import nim_everywhere
import nim_agent_harbor
import nim_agents/agent_harbor/approval_requests
import nim_agents/agent_harbor/[fleet_records, fleet_fold, inbox_cursor,
  operator_actions, operator_action_requests]
import ./[data_source, host_messages, live_changes, session_follows]

export SessionStreamResetReason, isFinal, DefaultFinalSettleMs

type
  StreamKind* = enum
    ## A stream the source follows, each on its own worker.
    skLifecycle = "lifecycle"  ## `GET /api/v1/session-lifecycle/events`
    skInbox = "inbox"          ## `GET /api/v1/inbox/events`
    skSession = "session"      ## `GET /api/v1/sessions/{id}/events`, one per
                               ## followed session

  MessageKind = enum
    mkConnecting   ## the feed worker opens a connection
    mkConnected    ## that connection delivered its first frame
    mkDisconnected ## it ended or failed; `text` says why
    mkFrame        ## one feed frame: `event`, `data`, `id`
    mkFleet        ## a listing answered: `ok`, then `text` is the JSON body
                   ## or the error
    mkInboxRead    ## an inbox read answered (`loadId`), as `mkFleet`
    mkCursorAnswer ## a cursor post answered (`loadId` is the post's), as
                   ## `mkFleet`
    mkStreamGone   ## the server does not serve the stream: `text` says why
    mkSessionCount ## a followed session's history count: `ok`, then `text` is
                   ## the count or the error (`missing` for an unknown session)
    mkSessionDone  ## a session in a final state was read once and is not
                   ## followed live: `text` is its status
    mkSessionAgain ## a followed session's stream reconnected and is read
                   ## again from its start: `text` is the history's new count
    mkActionAnswer ## an action was answered (`loadId` is the action's): `ok`,
                   ## then `text` is the receipt's message or the refusal;
                   ## `missing` for a 404
    mkChangesPart  ## a part of a session's changes was read (`loadId`):
                   ## `part` says how it came out, `text` is the served body,
                   ## `data` why it was not served, `follow` how many
                   ## requests it took

  Message = object
    kind: MessageKind
    stream: StreamKind     ## which stream posted it (stream messages)
    session: string        ## the session of an `skSession` stream's message
    follow: int            ## which follow of that session posted it
    event, data, id: string
    ok, missing: bool
    text: string
    loadId: int
    part: PartOutcome

  PostJob = object
    ## One cursor post for the poster worker.
    id: int
    cursorName: string
    direction: PressDirection
    expectedVersion: int64
    landedOn: string

  Shared = object
    ## What the host and the workers share. Allocated in shared memory and
    ## freed only when every worker that holds it has been joined.
    channel: Channel[Message]
    posts: Channel[PostJob]
      ## The cursor posts, in the order pressed, for the poster worker.
    stop: Atomic[bool]

  Connection = object
    baseUrl: string
    authKind: AuthKind
    token: string

  StreamArgs = object
    kind: StreamKind
    conn: Connection
    shared: ptr Shared
    after: string
    readTimeoutMs, minBackoffMs, maxBackoffMs: int
    sessionId: string
      ## The session an `skSession` worker follows.
    follow: int
      ## Which follow of the session it is: each load that starts following
      ## a session is a new one, so what an earlier follow posted and the
      ## host has not taken yet is told apart and dropped.
    halt: ptr Atomic[bool]
      ## An `skSession` worker's own stop, set by `unfollowSession` (nil for
      ## the source's other streams, which stop with the source).
    alreadyRead: int
      ## An `skSession` worker started again for a session the host has read
      ## (it left a final state): the frames the host holds.
    followEnded: bool
      ## Follow a session in a final state live too (a test exercising the
      ## stream's reconnects on a session that has ended).
    finalSettleMs: int
      ## How long after a final session's newest event its stream stays
      ## open for the events still written then (`DefaultFinalSettleMs`).

  LoadWork = enum
    lwFleet      ## read the newest page of sessions
    lwInboxRead  ## read the inbox with a cursor
    lwPoster     ## send the cursor posts until the source closes
    lwAction     ## send one operator action
    lwChanges    ## read one part of a session's changes

  LoadArgs = object
    conn: Connection
    shared: ptr Shared
    loadId: int
    pageSize: int
    work: LoadWork
    cursorName: string
    request: HttpRequest
      ## `lwAction`: the action's request, built on the host's thread.
    what: string
      ## `lwAction`: the action, named in an error.
    route: ChangesRoute
      ## `lwChanges`: the part's route.
    check: HttpRequest
      ## `lwChanges`: the session check, built on the host's thread.

  StreamState = object
    connected: bool
    error: string
    connections: int
    cursor: string

  SessionWorker = object
    ## A followed session's worker; what it read is in `follows`.
    worker: ref Thread[StreamArgs]
    halt: ptr Atomic[bool]
    follow: int
      ## The follow its messages carry (`StreamArgs.follow`).

  EndedWorker = object
    ## A session worker told to stop, kept until it has and joined then.
    worker: ref Thread[StreamArgs]
    halt: ptr Atomic[bool]

  LiveDataSource* = ref object of AgentHarborDataSource
    conn: Connection
    shared: ptr Shared
    streams: seq[ref Thread[StreamArgs]]
    states: array[StreamKind, StreamState]
    loads: seq[ref Thread[LoadArgs]]
    pendingLoads: Table[int, FleetCallback]
    nextLoad: int
    pageSize: int
    frameSubscribers: Subscribers[FleetFrame]
    resetSubscribers: Subscribers[StreamReset]
    noticeSubscribers: Subscribers[InboxNotice]
    pendingReads: Table[int, InboxReadCallback]
    pendingPosts: Table[int, CursorAnswerCallback]
    pendingActions: Table[int, PendingAction]
    refusedActions: seq[PendingAction]
      ## Actions the source does not send, answered on the next `pump()`.
    approvalDecider: ApprovalRequestDecider
      ## Decides an agent's approval request for this source, when the host
      ## supplied one (`useApprovalDecider`); nil otherwise.
    decidedActions: seq[DecidedAction]
      ## Approval requests the decider has answered, answered on the next
      ## `pump()`.
    pendingChanges: Table[int, proc(read: PartRead) {.closure.}]
      ## The reads of a session's changes out on workers, by load.
    refusedChanges: seq[proc() {.closure.}]
      ## Reads of a session's changes the source does not send (a session
      ## id or a path that names nothing), answered from `pump()`.
    diffSnapshots: Table[string, string]
      ## Each session's head snapshot, as its latest diff named it: its
      ## files are read at it. Absent for an in-place session.
    failedReadLog: proc(line: string) {.closure.}
      ## Where each failed read of a session's changes is written
      ## (`logFailedReads`); standard error when nil.
    streamArgs: StreamArgs
      ## The settings the source's streams start with.
    inboxStarted, posterStarted: bool
    nextInboxChangeMs: int64
      ## When the next item's warmth changes (0 for none known).
    sessions: Table[string, SessionWorker]
      ## The followed sessions' workers, by id.
    follows: SessionFollows
      ## What each followed session has read, its waiting loads and its
      ## reset subscribers (shared with the window's host-fed source).
    ended: seq[EndedWorker]
      ## Session workers told to stop that have not finished yet.
    nextFollow: int
      ## The last follow started (`StreamArgs.follow`).
    closed: bool

  PendingAction = object
    ## An action out on a worker: who to answer, the action as it is kept
    ## (its secrets forgotten), and, for a refused one, why.
    done: ActionCallback
    action: OperatorAction
    error: string

  DecidedAction = object
    ## An approval request's verdict the decider has answered.
    done: ActionCallback
    action: OperatorAction
    outcome: ApprovalRequestOutcome

  Retired = object
    ## A closed source's workers that had not finished, and their channel.
    shared: ptr Shared
    streams: seq[ref Thread[StreamArgs]]
    loads: seq[ref Thread[LoadArgs]]
    halts: seq[ptr Atomic[bool]]
      ## The session workers' stops, freed with the channel.

var retired {.threadvar.}: seq[Retired]

proc nowMs(): int64 = int64(epochTime() * 1000)

proc clientOf(conn: Connection): HarborClient =
  newNativeHarborClient(conn.baseUrl,
    HarborAuth(kind: conn.authKind, token: conn.token))

proc stopping(shared: ptr Shared): bool = shared.stop.load()

proc post(shared: ptr Shared; message: sink Message) =
  shared.channel.send(message)

# ---------------------------------------------------------------------------
# Workers
# ---------------------------------------------------------------------------

proc waitOrStop(shared: ptr Shared; ms: int) =
  var left = ms
  while left > 0 and not shared.stopping:
    sleep(min(left, 20))
    left -= 20

proc followLifecycle(args: StreamArgs) =
  ## Follows the lifecycle feed until told to stop, reconnecting from the
  ## last cursor read.
  block:
    var client = clientOf(args.conn)
    client.frameStreamTransport = nativeHarborFrameStream(args.readTimeoutMs)
    let shared = args.shared
    var cursor = args.after
    var wait = args.minBackoffMs
    while not shared.stopping:
      shared.post Message(kind: mkConnecting, stream: args.kind)
      var delivered = false
      try:
        client.followSessionLifecycle(proc(frame: SseFrame): bool =
          if shared.stopping: return false
          if not delivered:
            delivered = true
            shared.post Message(kind: mkConnected, stream: args.kind)
          # The cursor to resume from: a lifecycle frame's id, or the
          # cursor in a resync or caught_up frame's data.
          let decoded = lifecycleFrameOf(frame.event, frame.data, frame.id)
          if decoded.cursor.len > 0: cursor = decoded.cursor
          shared.post Message(kind: mkFrame, stream: args.kind, event: frame.event,
            data: frame.data, id: frame.id)
          true, after = cursor)
        if not shared.stopping:
          shared.post Message(kind: mkDisconnected, stream: args.kind,
            text: "the feed ended")
      except CatchableError as error:
        if not shared.stopping:
          shared.post Message(kind: mkDisconnected, stream: args.kind,
            text: error.msg)
      if delivered: wait = args.minBackoffMs
      shared.waitOrStop(wait)
      if not delivered: wait = min(wait * 2, args.maxBackoffMs)

proc followInboxStream(args: StreamArgs) =
  ## Follows the inbox stream until told to stop, reconnecting with the id of
  ## the last frame read (the stream starts over with a `resync` either way).
  ## A server that answers 404 has no inbox stream: said once, then left.
  block:
    var client = clientOf(args.conn)
    client.frameStreamTransport = nativeHarborFrameStream(args.readTimeoutMs)
    let shared = args.shared
    var lastId = args.after
    var wait = args.minBackoffMs
    while not shared.stopping:
      shared.post Message(kind: mkConnecting, stream: args.kind)
      var delivered = false
      try:
        client.followInbox(proc(frame: SseFrame): bool =
          if shared.stopping: return false
          if not delivered:
            delivered = true
            shared.post Message(kind: mkConnected, stream: args.kind)
          if frame.id.len > 0: lastId = frame.id
          shared.post Message(kind: mkFrame, stream: args.kind, event: frame.event,
            data: frame.data, id: frame.id)
          true, lastEventId = lastId)
        if not shared.stopping:
          shared.post Message(kind: mkDisconnected, stream: args.kind,
            text: "the inbox stream ended")
      except CatchableError as error:
        if shared.stopping: break
        if "(HTTP 404)" in error.msg:
          shared.post Message(kind: mkStreamGone, stream: args.kind,
            text: "the server does not serve the inbox stream: " & error.msg)
          break
        shared.post Message(kind: mkDisconnected, stream: args.kind,
          text: error.msg)
      if delivered: wait = args.minBackoffMs
      shared.waitOrStop(wait)
      if not delivered: wait = min(wait * 2, args.maxBackoffMs)

proc halted(args: StreamArgs): bool =
  ## Whether the worker must stop: its source closed, or (a session's worker)
  ## the session is no longer followed.
  args.shared.stopping or (not args.halt.isNil and args.halt[].load())

proc waitOrHalt(args: StreamArgs; ms: int) =
  var left = ms
  while left > 0 and not args.halted:
    sleep(min(left, 20))
    left -= 20

proc readCount(client: HarborClient; args: StreamArgs): Message =
  ## The session's history count, as a `mkSessionCount` message.
  result = Message(kind: mkSessionCount, stream: skSession,
                   session: args.sessionId, follow: args.follow)
  try:
    let history = client.readEventHistoryJson(args.sessionId, limit = 1)
    result.text = $history{"total_count"}.getInt(0)
    result.ok = true
  except CatchableError as error:
    result.text = error.msg
    result.missing = "(HTTP 404)" in error.msg

proc statusOf(client: HarborClient; id: string): string =
  ## The session's status ("" when it cannot be read).
  try: client.fetchTaskReport(id).status
  except CatchableError: ""

proc readHistory(client: HarborClient; id: string; total: int;
                 ok: var bool): seq[string] =
  ## Every event of the session's history, oldest first, as JSON text, read
  ## page by page (200, newest first). A page after the first asks for the
  ## events up to and including the previous page's oldest millisecond, and
  ## drops the ones it already has at that millisecond, so events sharing a
  ## boundary millisecond are neither lost nor doubled. `ok` is false when
  ## the events read are not the history's `total_count` as its first page
  ## gave it, or that is less than `total`, the count read before: a history
  ## that grew since (a server still writing a final session's last events)
  ## is read whole, its new events included.
  var newestFirst: seq[string]
  var pageTotal = -1
  var before = 0'i64
  var boundary: seq[string]
    ## The events already read at the previous page's oldest millisecond.
  ok = false
  try:
    while true:
      let page = client.readEventHistoryJson(id, limit = 200,
        before = (if before > 0: before + 1 else: 0'i64))
      if pageTotal < 0: pageTotal = page{"total_count"}.getInt(-1)
      let events = page{"events"}
      if events.isNil or events.kind != JArray or events.len == 0: break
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
      if not page{"has_more"}.getBool(false) or added == 0: break
      if oldest == before: boundary.add atOldest
      else: boundary = atOldest
      before = oldest
  except CatchableError:
    return
  ok = pageTotal >= total and newestFirst.len == max(pageTotal, 0)
  for i in countdown(newestFirst.high, 0): result.add newestFirst[i]

proc settleFinal(client: var HarborClient; args: StreamArgs; posted: var int;
                 events: seq[string]) =
  ## A final session's last events: the server may still write some after
  ## its terminal status (`ah` 0.6.17 wrote `status: failed` three times, the
  ## last about 96 ms after the first), which a history read between them
  ## missed. Its stream stays open until `finalSettleMs` after its newest
  ## event (`settleUntil`), its replay of what was read skipped and every
  ## event after it posted; then its count is read again, and what landed
  ## since is read from its history. A session that ended earlier than that
  ## opens no stream.
  let shared = args.shared
  let until = settleUntil(events, args.finalSettleMs, nowMs())
  if until > nowMs() and not args.halted:
    client.frameStreamTransport = nativeHarborFrameStream(args.readTimeoutMs,
                                                          untilEpochMs = until)
    let read = posted
    var replayed, added = 0
    try:
      client.followSessionEvents(args.sessionId, proc(frame: SseFrame): bool =
        if args.halted: return false
        if replayed < read:
          inc replayed      # the replay of an event already posted
          return true
        inc added
        shared.post Message(kind: mkFrame, stream: skSession,
          session: args.sessionId, follow: args.follow, event: frame.event,
          data: frame.data, id: frame.id)
        true)
    except CatchableError:
      discard
    posted += added
  if args.halted: return
  let again = client.readCount(args)
  if not again.ok: return
  let total = try: parseInt(again.text) except ValueError: 0
  if total <= posted: return
  var complete = false
  let all = client.readHistory(args.sessionId, total, complete)
  if args.halted or not complete: return
  for i in posted ..< all.len:
    shared.post Message(kind: mkFrame, stream: skSession,
      session: args.sessionId, follow: args.follow, event: "session", data: all[i])
  posted = all.len

proc followSession(args: StreamArgs) =
  ## Follows one session's events until told to stop.
  ##
  ## First its count (the history's `total_count`), posted before any frame,
  ## so the host knows where what follows ends. A session in a final state
  ## is read once from its history and not followed (`mkSessionDone`): an
  ## ended session's stream stays open and silent, and would stall and
  ## reconnect for as long as its tab is open. Only its last events are
  ## awaited, for a short while (`settleFinal`). Any other session is
  ## followed live from its stream, which replays the session first.
  ##
  ## A reconnect cannot resume after the last event read: Agent Harbor's
  ## session stream gives its live frames no id, and replays a session in
  ## another order than it sent it live (interim, until it can be resumed).
  ## So a reconnect reads the count again. Unchanged, the session is as the
  ## host read it: the replay holds exactly the events read, and that many
  ## frames are skipped, with no reset. Changed, the session is read again
  ## from its start (`mkSessionAgain`), which resets that session's views.
  block:
    let shared = args.shared
    var client = clientOf(args.conn)
    var posted = args.alreadyRead
      ## The frames posted (or, started again, the frames the host holds).
    var lastCount = args.alreadyRead
      ## The count read last: what an unchanged session still answers. Not
      ## compared with `posted`: a daemon's stream and its history count a
      ## session's events differently.
    if posted == 0:
      let first = client.readCount(args)
      if args.halted: return
      shared.post first
      if not first.ok: return
      let total = max(0, parseInt(first.text))
      lastCount = total
      let status = if args.followEnded: "" else: client.statusOf(args.sessionId)
      if status.isFinal:
        var complete = false
        let events = client.readHistory(args.sessionId, total, complete)
        if args.halted: return
        if complete:
          for data in events:
            shared.post Message(kind: mkFrame, stream: skSession,
              session: args.sessionId, follow: args.follow, event: "session", data: data)
          posted = events.len
          client.settleFinal(args, posted, events)
          if args.halted: return
          shared.post Message(kind: mkSessionDone, stream: skSession,
            session: args.sessionId, follow: args.follow, text: status)
          return
        # The history did not add up: read the stream's replay of the
        # session once, then close it.
        client.frameStreamTransport = nativeHarborFrameStream(args.readTimeoutMs)
        try:
          client.followSessionEvents(args.sessionId, proc(frame: SseFrame): bool =
            if args.halted or posted >= total: return false
            inc posted
            shared.post Message(kind: mkFrame, stream: skSession,
              session: args.sessionId, follow: args.follow, event: frame.event, data: frame.data,
              id: frame.id)
            posted < total)
        except CatchableError:
          discard
        if not args.halted:
          shared.post Message(kind: mkSessionDone, stream: skSession,
            session: args.sessionId, follow: args.follow, text: status)
        return
    client.frameStreamTransport = nativeHarborFrameStream(args.readTimeoutMs)
    var again = posted > 0
    var wait = args.minBackoffMs
    while not args.halted:
      var skip = 0
      if again:
        let count = client.readCount(args)
        if args.halted: break
        if not count.ok:
          shared.post Message(kind: mkDisconnected, stream: skSession,
            session: args.sessionId, follow: args.follow, text: count.text)
          args.waitOrHalt(wait)
          wait = min(wait * 2, args.maxBackoffMs)
          continue
        let total = max(0, parseInt(count.text))
        if total == lastCount:
          skip = posted       # unchanged: every frame was read
        else:
          shared.post Message(kind: mkSessionAgain, stream: skSession,
            session: args.sessionId, follow: args.follow, ok: true, text: count.text)
          posted = 0
          lastCount = total
      again = true
      shared.post Message(kind: mkConnecting, stream: skSession,
                          session: args.sessionId, follow: args.follow)
      var delivered = false
      var seen = 0
      try:
        client.followSessionEvents(args.sessionId, proc(frame: SseFrame): bool =
          if args.halted: return false
          if not delivered:
            delivered = true
            shared.post Message(kind: mkConnected, stream: skSession,
                                session: args.sessionId, follow: args.follow)
          inc seen
          if seen <= skip: return true
          inc posted
          shared.post Message(kind: mkFrame, stream: skSession,
            session: args.sessionId, follow: args.follow, event: frame.event, data: frame.data,
            id: frame.id)
          true)
        if not args.halted:
          shared.post Message(kind: mkDisconnected, stream: skSession,
            session: args.sessionId, follow: args.follow, text: "the session's stream ended")
      except CatchableError as error:
        if args.halted: break
        shared.post Message(kind: mkDisconnected, stream: skSession,
          session: args.sessionId, follow: args.follow, text: error.msg)
      if delivered: wait = args.minBackoffMs
      args.waitOrHalt(wait)
      if not delivered: wait = min(wait * 2, args.maxBackoffMs)

proc followStream(args: StreamArgs) {.thread.} =
  ## A stream worker: follows the stream its kind names.
  {.cast(gcsafe).}:
    case args.kind
    of skLifecycle: followLifecycle(args)
    of skInbox: followInboxStream(args)
    of skSession: followSession(args)

proc readInbox(args: LoadArgs) =
  ## Reads the inbox with the cursor and posts the answer as JSON text.
  var message = Message(kind: mkInboxRead, loadId: args.loadId)
  try:
    message.text = $clientOf(args.conn).getInbox(
      InboxQuery(cursor: args.cursorName))
    message.ok = true
  except CatchableError as error:
    message.text = error.msg
  if not args.shared.stopping:
    args.shared.post message

proc sendPosts(args: LoadArgs) =
  ## The poster: sends the cursor posts one at a time, in the order they were
  ## pressed, until the source closes, and posts each answer as JSON text.
  let client = clientOf(args.conn)
  let shared = args.shared
  while not shared.stopping:
    let (got, job) = shared.posts.tryRecv()
    if not got:
      shared.waitOrStop(10)
      continue
    var message = Message(kind: mkCursorAnswer, loadId: job.id)
    try:
      let direction = if job.direction == pdNext: icNext else: icPrev
      message.text = $client.moveInboxCursor(job.cursorName,
        cursorMove(direction, job.expectedVersion, job.landedOn))
      message.ok = true
    except CatchableError as error:
      message.text = error.msg
    if not shared.stopping:
      shared.post message

proc sendAction(args: LoadArgs) =
  ## An action worker: sends the action's request and posts the answer. A
  ## refusal, an error status or an `accepted: false` answer alike, is
  ## posted as one (`actionOutcomeOf`), never as accepted.
  var message = Message(kind: mkActionAnswer, loadId: args.loadId)
  try:
    let answer = actionOutcomeOf(
      clientOf(args.conn).transport.request(args.request), args.what)
    message.ok = true
    message.text = actionReceiptWords(answer)
  except HarborActionRefused as refused:
    message.text = refused.msg
    message.missing = refused.status == 404
  except CatchableError as error:
    message.text = "the " & args.what & " was not answered: " & error.msg
  if not args.shared.stopping:
    args.shared.post message

proc readChanges(args: LoadArgs) =
  ## Reads one part of a session's changes through the answer rules
  ## (`live_changes.readPart`): a capture still running is read again while
  ## the source is open, and a 404 is decided with the session check.
  let client = clientOf(args.conn)
  let shared = args.shared
  let io = ChangesIo(
    send: proc(request: HttpRequest): Reply =
      try: Reply(answered: true, response: client.transport.request(request))
      except CatchableError as error: Reply(answered: false, failure: error.msg),
    wait: proc(ms: int): bool =
      shared.waitOrStop(ms)
      not shared.stopping)
  let read = readPart(io, args.route, args.request, args.check)
  if not shared.stopping:
    shared.post Message(kind: mkChangesPart, loadId: args.loadId, part: read.outcome,
                        text: read.body, data: read.reason, follow: read.reads)

proc listFleet(args: LoadArgs)

proc loadOnce(args: LoadArgs) {.thread.} =
  ## A load worker: a listing, an inbox read, the poster, or an action.
  {.cast(gcsafe).}:
    case args.work
    of lwFleet: listFleet(args)
    of lwInboxRead: readInbox(args)
    of lwPoster: sendPosts(args)
    of lwAction: sendAction(args)
    of lwChanges: readChanges(args)

proc listFleet(args: LoadArgs) =
  ## A listing: read the newest page and post it as JSON text, with the
  ## server's total.
  block:
    var message = Message(kind: mkFleet, loadId: args.loadId)
    try:
      let page = clientOf(args.conn).listSessions(
        SessionListQuery(page: 1, perPage: args.pageSize))
      var node = newJObject()
      var list = newJArray()
      for item in page.items: list.add item
      node["items"] = list
      node["total"] = %page.total
      message.ok = true
      message.text = $node
    except CatchableError as error:
      message.text = error.msg
    if not args.shared.stopping:
      args.shared.post message

# ---------------------------------------------------------------------------
# Retiring workers after close
# ---------------------------------------------------------------------------

proc finished[T](thread: ref Thread[T]): bool =
  thread.isNil or not thread[].running

proc reapRetired() =
  ## Joins the workers of closed sources that have finished, and frees their
  ## channel once all of a source's have.
  var kept: seq[Retired]
  for entry in retired.mitems:
    var loads: seq[ref Thread[LoadArgs]]
    for load in entry.loads:
      if load.finished: joinThread(load[]) else: loads.add load
    entry.loads = loads
    var streams: seq[ref Thread[StreamArgs]]
    for stream in entry.streams:
      if stream.finished: joinThread(stream[]) else: streams.add stream
    entry.streams = streams
    if entry.streams.len == 0 and entry.loads.len == 0:
      entry.shared.channel.close()
      entry.shared.posts.close()
      deallocShared(entry.shared)
      for halt in entry.halts: deallocShared(halt)
    else:
      kept.add entry
  retired = kept

# ---------------------------------------------------------------------------
# The source
# ---------------------------------------------------------------------------

proc newLiveDataSource*(baseUrl: string; auth = HarborAuth(kind: akNone);
                        after = ""; readTimeoutMs = 30_000;
                        minBackoffMs = 250; maxBackoffMs = 30_000;
                        fleetPageSize = 200;
                        followEnded = false;
                        finalSettleMs = DefaultFinalSettleMs): LiveDataSource =
  ## A source over the server at `baseUrl`, starting its stream workers now.
  ## `after` resumes the lifecycle feed from a cursor a previous source
  ## applied ("" for none). `readTimeoutMs` is how long a stream may stay
  ## silent before its worker reconnects; a quiet fleet costs one reconnect
  ## per period. `fleetPageSize` is how many of the newest sessions
  ## `loadFleet` reads (the server's maximum page is 200). `finalSettleMs`
  ## is how long after a final session's newest event its stream stays open
  ## for the events a server still writes then (0: none; the count is read
  ## again all the same).
  reapRetired()
  let shared = cast[ptr Shared](allocShared0(sizeof(Shared)))
  shared.channel.open()
  shared.posts.open()
  let conn = Connection(baseUrl: baseUrl, authKind: auth.kind, token: auth.token)
  result = LiveDataSource(label: "live: " & baseUrl, conn: conn,
    shared: shared, pendingLoads: initTable[int, FleetCallback](),
    pageSize: clamp(fleetPageSize, 1, 200),
    pendingReads: initTable[int, InboxReadCallback](),
    pendingPosts: initTable[int, CursorAnswerCallback](),
    pendingActions: initTable[int, PendingAction](),
    pendingChanges: initTable[int, proc(read: PartRead) {.closure.}](),
    streamArgs: StreamArgs(conn: conn, shared: shared,
      readTimeoutMs: readTimeoutMs, minBackoffMs: max(1, minBackoffMs),
      maxBackoffMs: max(minBackoffMs, maxBackoffMs), followEnded: followEnded,
      finalSettleMs: max(0, finalSettleMs)))
  result.states[skLifecycle].cursor = after
  for kind in [skLifecycle]:
    var thread: ref Thread[StreamArgs]
    new thread
    createThread(thread[], followStream, StreamArgs(kind: kind, conn: conn,
      shared: shared, after: (if kind == skLifecycle: after else: ""),
      readTimeoutMs: readTimeoutMs, minBackoffMs: max(1, minBackoffMs),
      maxBackoffMs: max(minBackoffMs, maxBackoffMs)))
    result.streams.add thread

proc connected*(source: LiveDataSource; stream = skLifecycle): bool =
  ## True while the stream's current connection has delivered a frame.
  source.states[stream].connected

proc lastError*(source: LiveDataSource; stream = skLifecycle): string =
  ## Why the stream's last connection ended ("" while connected).
  source.states[stream].error

proc connections*(source: LiveDataSource; stream = skLifecycle): int =
  ## The stream's connections opened so far, pumped.
  source.states[stream].connections

proc cursor*(source: LiveDataSource; stream = skLifecycle): string =
  ## The cursor of the stream's last frame delivered: for the lifecycle
  ## feed, what a later source passes as `after` to resume where this one
  ## stopped.
  source.states[stream].cursor

proc pending*(source: LiveDataSource): int =
  ## Messages the workers posted that `pump()` has not delivered yet.
  if source.closed: 0 else: source.shared.channel.peek()

proc stopped*(source: LiveDataSource): bool =
  ## True once every stream worker has finished (after `close`, at its read
  ## deadline).
  for stream in source.streams:
    if not stream.finished: return false
  for follow in source.sessions.values:
    if not follow.worker.finished: return false
  for ended in source.ended:
    if not ended.worker.finished: return false
  true

proc followAgain(source: LiveDataSource; id: string)

proc deliverLifecycleFrame(source: LiveDataSource; message: Message) =
  let frame = lifecycleFrameOf(message.event, message.data, message.id)
  if frame.cursor.len > 0: source.states[skLifecycle].cursor = frame.cursor
  let at = nowMs()
  discard source.frameSubscribers.broadcast(
    success(lifecycleFrame(frame, if frame.atMs > 0: frame.atMs else: at)))
  if frame.event == "resync":
    discard source.resetSubscribers.broadcast(success(StreamReset(atMs: at,
      reason: "the server could not replay the feed (" & frame.reason & ")")))
  # A session read once in a final state that leaves it is followed again.
  if frame.sessionId.len > 0 and frame.status.len > 0 and
     not frame.status.isFinal and source.follows.isRead(frame.sessionId):
    source.followAgain(frame.sessionId)

proc deliverInboxFrame(source: LiveDataSource; message: Message) =
  let notice = inboxNoticeOf(message.event, message.data, message.id)
  if message.id.len > 0: source.states[skInbox].cursor = message.id
  if notice.nextChangeAtMs > 0: source.nextInboxChangeMs = notice.nextChangeAtMs
  discard source.noticeSubscribers.broadcast(success(notice))

proc deliverInboxTime(source: LiveDataSource) =
  ## When the next item's warmth changes, a `changed` notice of the source's
  ## own, so the subscribers read the inbox again.
  if source.nextInboxChangeMs <= 0 or nowMs() < source.nextInboxChangeMs: return
  source.nextInboxChangeMs = 0
  discard source.noticeSubscribers.broadcast(success(InboxNotice(kind: inChanged,
    reasons: @["nextChangeAt"])))

proc stopFollowing(source: LiveDataSource; id: string) =
  ## Tells session `id`'s worker to stop and forgets the session; its loads
  ## still waiting are not answered. The worker is joined once it has left.
  var follow: SessionWorker
  source.follows.stop(id)
  if not source.sessions.pop(id, follow): return
  follow.halt[].store(true)
  source.ended.add EndedWorker(worker: follow.worker, halt: follow.halt)

proc joinEndedSessions(source: LiveDataSource) =
  var kept: seq[EndedWorker]
  for ended in source.ended:
    if ended.worker.finished:
      joinThread(ended.worker[])
      deallocShared(ended.halt)
    else:
      kept.add ended
  source.ended = kept

proc answerSessionLoads(source: LiveDataSource) =
  ## Answers the loads of every followed session whose replay has been read,
  ## with every event read so far, oldest first. Called from `pump()` only,
  ## so no load answers inside the load call.
  for (callbacks, history) in source.follows.readyLoads():
    for done in callbacks:
      if source.closed: return
      done(success(history))

proc deliverSessionCount(source: LiveDataSource; message: Message) =
  ## The history's count for a followed session; a session that cannot be
  ## read answers its loads (`missing` when the server does not know it) and
  ## is no longer followed.
  let outcome = source.follows.count(message.session, message.ok,
    message.missing, message.text)
  if not outcome.dropped: return
  source.stopFollowing(message.session)
  for done in outcome.waiting:
    if source.closed: return
    done(outcome.answer)

proc deliverSessionFrame(source: LiveDataSource; message: Message) =
  ## A followed session's frame: part of the replay the loads wait for, or,
  ## after it, an `ffEvent` frame numbered by its place in the session.
  var live: FleetFrame
  if source.follows.frame(message.session, message.data, live):
    discard source.frameSubscribers.broadcast(success(live))

proc sessionState(source: LiveDataSource; message: Message) =
  ## A followed session's connection state.
  case message.kind
  of mkConnecting: source.follows.connecting(message.session)
  of mkConnected: source.follows.connected(message.session)
  of mkDisconnected: source.follows.disconnected(message.session, message.text)
  else: discard

proc answerInboxRead(source: LiveDataSource; message: Message) =
  var done: InboxReadCallback
  if not source.pendingReads.pop(message.loadId, done): return
  done(inboxReadResult(message.ok, message.text))

proc answerCursorPost(source: LiveDataSource; message: Message) =
  var done: CursorAnswerCallback
  if not source.pendingPosts.pop(message.loadId, done): return
  done(cursorAnswerResult(message.ok, message.text))

proc answerAction(source: LiveDataSource; message: Message) =
  var pending: PendingAction
  if not source.pendingActions.pop(message.loadId, pending): return
  if message.ok:
    pending.done(success(ActionReceipt(action: pending.action,
      message: message.text)))
  else:
    var answer = failure[ActionReceipt](message.text)
    answer.value.action = pending.action
    answer.missing = message.missing
    pending.done(answer)

proc logFailedRead(source: LiveDataSource; line: string) =
  if source.failedReadLog.isNil: stderr.writeLine line
  else: source.failedReadLog(line)

proc answerChangesPart(source: LiveDataSource; message: Message) =
  var done: proc(read: PartRead) {.closure.}
  if not source.pendingChanges.pop(message.loadId, done): return
  let read = PartRead(outcome: message.part, body: message.text,
                      reason: message.data, reads: message.follow)
  if read.outcome != poServed: source.logFailedRead(read.reason)
  done(read)

proc answerRefusedChanges(source: LiveDataSource) =
  ## The reads the source does not send, refused on this pump rather than
  ## inside the load.
  let refused = source.refusedChanges
  source.refusedChanges = @[]
  for answer in refused:
    if source.closed: return
    answer()

proc answerRefusedActions(source: LiveDataSource) =
  ## The actions the source does not send, refused on this pump rather than
  ## inside `submitAction`.
  let refused = source.refusedActions
  source.refusedActions = @[]
  for pending in refused:
    if source.closed: return
    var answer = failure[ActionReceipt](pending.error)
    answer.value.action = pending.action
    pending.done(answer)

proc answerDecidedActions(source: LiveDataSource) =
  ## The approval requests the decider has answered since the last pump: a
  ## decision as success, a refusal as a failure in the decider's words.
  let decidedNow = source.decidedActions
  source.decidedActions = @[]
  for d in decidedNow:
    if source.closed: return
    var answer =
      case d.outcome.kind
      of aoDecided:
        success(ActionReceipt(action: d.action, message: "approval request " &
          d.action.requestId & (if d.outcome.approved: " approved" else: " rejected")))
      of aoRefused:
        failure[ActionReceipt](d.outcome.reason)
    answer.value.action = d.action
    d.done(answer)

proc useApprovalDecider*(source: LiveDataSource; decider: ApprovalRequestDecider) =
  ## Has `decider` decide the agent's approval requests this source is asked
  ## to decide (`decideApprovalRequest`), instead of refusing them. The host
  ## supplies it; nil removes it.
  source.approvalDecider = decider

method decidesApprovalRequests*(source: LiveDataSource): bool =
  source.approvalDecider != nil and source.approvalDecider.available

proc pump*(source: LiveDataSource): int =
  ## Delivers what the workers have posted, on the caller's thread: frames
  ## and resets to the subscribers, listings to the loads waiting for them.
  ## Returns the number of messages handled. Call it from the UI loop; it
  ## never blocks.
  if source.closed: return 0
  var loads: seq[ref Thread[LoadArgs]]
  for load in source.loads:
    if load.finished: joinThread(load[]) else: loads.add load
  source.loads = loads
  while not source.closed:
    let (got, message) = source.shared.channel.tryRecv()
    if not got: break
    inc result
    # A session's message from a follow that is no longer the session's
    # (unfollowed, then perhaps loaded again) is stale: dropped.
    if message.stream == skSession and
        (not source.sessions.hasKey(message.session) or
         source.sessions[message.session].follow != message.follow):
      continue
    if message.stream == skSession and
        message.kind in {mkConnecting, mkConnected, mkDisconnected}:
      source.sessionState(message)
      continue
    case message.kind
    of mkConnecting:
      inc source.states[message.stream].connections
    of mkConnected:
      source.states[message.stream].connected = true
      source.states[message.stream].error = ""
    of mkDisconnected:
      source.states[message.stream].connected = false
      source.states[message.stream].error = message.text
    of mkSessionCount:
      source.deliverSessionCount(message)
    of mkSessionAgain:
      # Only that session's views start over: the strip and the other views
      # have their own feed, and nothing of theirs was void.
      source.follows.again(message.session, message.text)
    of mkSessionDone:
      source.follows.done(message.session)
    of mkFrame:
      case message.stream
      of skLifecycle: source.deliverLifecycleFrame(message)
      of skInbox: source.deliverInboxFrame(message)
      of skSession: source.deliverSessionFrame(message)
    of mkStreamGone:
      source.states[message.stream].connected = false
      source.states[message.stream].error = message.text
    of mkInboxRead:
      source.answerInboxRead(message)
    of mkCursorAnswer:
      source.answerCursorPost(message)
    of mkActionAnswer:
      source.answerAction(message)
    of mkChangesPart:
      source.answerChangesPart(message)
    of mkFleet:
      var done: FleetCallback
      if source.pendingLoads.pop(message.loadId, done):
        if not message.ok:
          done(failure[FleetSnapshot](message.text))
        else:
          try:
            done(success(fleetSnapshotFromJson(parseJson(message.text),
              nowMs(), source.label)))
          except CatchableError as error:
            done(failure[FleetSnapshot]("unreadable session list: " & error.msg))
  if not source.closed: source.answerRefusedActions()
  if not source.closed: source.answerRefusedChanges()
  if not source.closed: source.answerDecidedActions()
  if not source.closed: source.answerSessionLoads()
  if not source.closed: source.deliverInboxTime()
  if not source.closed: source.joinEndedSessions()

proc close*(source: LiveDataSource) =
  ## Stops the source: nothing is delivered after it returns, every
  ## subscription it held is ended (each handle reads inactive), as is every
  ## one made after it, and waiting loads are never answered. It does not
  ## wait for a worker's blocking read.
  if source.closed: return
  source.closed = true
  source.shared.stop.store(true)
  source.pendingLoads.clear()
  source.pendingReads.clear()
  source.pendingPosts.clear()
  source.pendingActions.clear()
  source.refusedActions = @[]
  source.decidedActions = @[]
  source.pendingChanges.clear()
  source.refusedChanges = @[]
  # Ending, not just dropping, the subscriptions: a subscriber's handle then
  # reads inactive, so it can tell a closed source from a quiet one.
  source.frameSubscribers.endAll()
  source.resetSubscribers.endAll()
  source.noticeSubscribers.endAll()
  source.follows.clear()
  var streams = source.streams
  var halts: seq[ptr Atomic[bool]]
  for follow in source.sessions.values:
    streams.add follow.worker
    halts.add follow.halt
  for ended in source.ended:
    streams.add ended.worker
    halts.add ended.halt
  source.sessions.clear()
  source.ended = @[]
  retired.add Retired(shared: source.shared, streams: streams,
    loads: source.loads, halts: halts)
  source.loads = @[]
  reapRetired()

method loadFleet*(source: LiveDataSource; done: FleetCallback) =
  ## Lists every session on a worker; `done` is called from `pump()`.
  if source.closed:
    done(failure[FleetSnapshot]("the live source is closed"))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingLoads[id] = done
  var thread: ref Thread[LoadArgs]
  new thread
  createThread(thread[], loadOnce, LoadArgs(conn: source.conn,
    shared: source.shared, loadId: id, pageSize: source.pageSize))
  source.loads.add thread

method subscribeFleetFrames*(source: LiveDataSource;
    callback: FeedCallback[FleetFrame]): Subscription[FleetFrame] =
  ## The fleet's frames, from `pump()`; once closed, an ended handle.
  if source.closed: return closedSubscription[FleetFrame]()
  source.frameSubscribers.subscribe(callback)

method subscribeResets*(source: LiveDataSource;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  ## Told when the source starts over; once closed, an ended handle.
  if source.closed: return closedSubscription[StreamReset]()
  source.resetSubscribers.subscribe(callback)

# ---------------------------------------------------------------------------
# The inbox and its cursor
# ---------------------------------------------------------------------------

proc startWorker(source: LiveDataSource; args: LoadArgs) =
  var thread: ref Thread[LoadArgs]
  new thread
  createThread(thread[], loadOnce, args)
  source.loads.add thread

proc startInboxStream(source: LiveDataSource) =
  if source.inboxStarted or source.closed: return
  source.inboxStarted = true
  var args = source.streamArgs
  args.kind = skInbox
  var thread: ref Thread[StreamArgs]
  new thread
  createThread(thread[], followStream, args)
  source.streams.add thread

method loadInboxRead*(source: LiveDataSource; cursorName: string;
                      done: InboxReadCallback) =
  ## Reads the inbox with the cursor on a worker; `done` is called from
  ## `pump()`.
  if source.closed:
    done(failure[InboxRead]("the live source is closed"))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingReads[id] = done
  source.startWorker(LoadArgs(conn: source.conn, shared: source.shared,
    loadId: id, work: lwInboxRead, cursorName: cursorName))

method postInboxCursor*(source: LiveDataSource; name: string;
                        post: CursorPost; done: CursorAnswerCallback) =
  ## Queues the post for the poster worker, which sends the posts in the
  ## order they were queued; `done` is called from `pump()`.
  if source.closed:
    done(failure[CursorAnswer]("the live source is closed"))
    return
  if not source.posterStarted:
    source.posterStarted = true
    source.startWorker(LoadArgs(conn: source.conn, shared: source.shared,
      work: lwPoster))
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingPosts[id] = done
  source.shared.posts.send(PostJob(id: id, cursorName: name,
    direction: post.direction, expectedVersion: post.expectedVersion,
    landedOn: post.landedOn))

method subscribeInboxNotices*(source: LiveDataSource;
    callback: FeedCallback[InboxNotice]): Subscription[InboxNotice] =
  ## Starts the inbox stream with its first subscriber; once closed, an
  ## ended handle.
  if source.closed: return closedSubscription[InboxNotice]()
  source.startInboxStream()
  source.noticeSubscribers.subscribe(callback)

# ---------------------------------------------------------------------------
# One session's activity
# ---------------------------------------------------------------------------

proc startSessionWorker(source: LiveDataSource; sessionId: string; follow: int;
                        halt: ptr Atomic[bool]; alreadyRead: int): ref Thread[StreamArgs] =
  var args = source.streamArgs
  args.kind = skSession
  args.sessionId = sessionId
  args.follow = follow
  args.halt = halt
  args.alreadyRead = alreadyRead
  new result
  createThread(result[], followStream, args)

proc followAgain(source: LiveDataSource; id: string) =
  ## Session `id`, read once in a final state, left it (the lifecycle feed
  ## says): it is followed live from now on, its worker starting from the
  ## events the host holds, which an unchanged count keeps.
  if not source.sessions.hasKey(id) or not source.follows.isRead(id): return
  let old = source.sessions[id].worker
  if not old.finished: return
  joinThread(old[])
  source.follows.resumed(id)
  source.sessions[id].worker = source.startSessionWorker(id,
    source.sessions[id].follow, source.sessions[id].halt, source.follows.held(id))

method loadSessionEvents*(source: LiveDataSource; sessionId: string;
                          done: EventsCallback) =
  ## The session's events, oldest first, once its stream's replay has been
  ## read; `done` is called from `pump()`. The first load starts following
  ## the session (`following`), and its later events arrive as `ffEvent`
  ## frames until `unfollowSession`.
  if source.closed:
    done(failure[SessionEventHistory]("the live source is closed"))
    return
  if not source.follows.start(sessionId, done): return
  let halt = cast[ptr Atomic[bool]](allocShared0(sizeof(Atomic[bool])))
  inc source.nextFollow
  source.sessions[sessionId] = SessionWorker(halt: halt,
    follow: source.nextFollow,
    worker: source.startSessionWorker(sessionId, source.nextFollow, halt, 0))

proc following*(source: LiveDataSource; sessionId: string): bool =
  ## Whether the source follows session `sessionId` (loaded, and not
  ## unfollowed or found unreadable since).
  source.follows.follows(sessionId)

proc unfollowSession*(source: LiveDataSource; sessionId: string) =
  ## Stops following session `sessionId`: nothing more of it is delivered,
  ## including what its worker had read and not yet delivered. A later load
  ## follows it again from its start.
  source.stopFollowing(sessionId)

proc sessionConnections*(source: LiveDataSource; sessionId: string): int =
  ## The stream connections opened for session `sessionId` (0 for a session
  ## read once in a final state, or not followed).
  source.follows.connections(sessionId)

proc followedLive*(source: LiveDataSource; sessionId: string): bool =
  ## Whether session `sessionId` is followed live (not read once in a final
  ## state).
  source.follows.followedLive(sessionId)

method subscribeSessionResets*(source: LiveDataSource; sessionId: string;
    callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  ## Told when session `sessionId` is read again from its start (its stream
  ## reconnected and its count changed); once closed, an ended handle.
  if source.closed: return closedSubscription[StreamReset]()
  source.follows.subscribeResets(sessionId, callback)

method sessionConnection*(source: LiveDataSource;
                          sessionId: string): SessionConnection =
  ## The state of the source's connection for session `sessionId`'s events,
  ## from its worker's messages as `pump()` delivers them, and
  ## `unfollowSession`; `scDisconnected` once closed.
  source.follows.connection(sessionId)

method subscribeSessionConnection*(source: LiveDataSource; sessionId: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] =
  ## Told each time the state of the source's connection for session
  ## `sessionId` changes, from `pump()`, `loadSessionEvents` and
  ## `unfollowSession`; `close` tells each subscriber whose session was in
  ## another state that it is disconnected, and nothing after. Once closed,
  ## an ended handle.
  if source.closed: return closedSubscription[SessionConnection]()
  source.follows.subscribeConnection(sessionId, callback)

# ---------------------------------------------------------------------------
# The operator's actions
# ---------------------------------------------------------------------------

method submitAction*(source: LiveDataSource; action: OperatorAction;
                     done: ActionCallback) =
  ## Sends the action to the route `routeOf` names
  ## (`operator_action_requests`), each on its own worker, so a stop never
  ## waits behind the instruction it may be stopping; `done` is called from
  ## `pump()`. A refusal answers a failure with the server's reason
  ## (`missing` for a 404), and an action the source does not send answers
  ## a failure naming it, on the next `pump()`. The receipt's action has its
  ## secrets forgotten; the password travels only in the request.
  if source.closed:
    done(failure[ActionReceipt]("the live source is closed"))
    return
  var kept = action
  kept.clearSecrets()
  if action.kind == oaDecideApproval and action.scope == asRequest and
      source.approvalDecider != nil:
    # An agent's approval request goes to the host's decider, never to the
    # server from here: only the decider can have it signed (APR-AREQ12).
    var verdict: ApprovalRequestVerdict
    try:
      verdict = approvalRequestVerdictOf(action)
    except ValueError as error:
      source.refusedActions.add PendingAction(done: done, action: kept,
        error: error.msg)
      return
    let target = source
    source.approvalDecider.decide(verdict, proc(outcome: ApprovalRequestOutcome) =
      # Kept for the next `pump()`, even when the decider answers at once,
      # and dropped once the source is closed.
      if not target.closed:
        target.decidedActions.add DecidedAction(done: done, action: kept,
                                                outcome: outcome))
    return
  var request: HttpRequest
  try:
    request = clientOf(source.conn).operatorActionRequest(action)
  except HarborError as error:
    source.refusedActions.add PendingAction(done: done, action: kept,
      error: error.msg)
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingActions[id] = PendingAction(done: done, action: kept)
  source.startWorker(LoadArgs(conn: source.conn, shared: source.shared,
    loadId: id, work: lwAction, request: request, what: $action.kind))

# ---------------------------------------------------------------------------
# A session's changes
# ---------------------------------------------------------------------------

proc logFailedReads*(source: LiveDataSource; log: proc(line: string) {.closure.}) =
  ## Writes each failed read of a session's changes (its route, status,
  ## title and detail) to `log` instead of standard error.
  source.failedReadLog = log

proc readChangesPart(source: LiveDataSource; route: ChangesRoute;
                     sessionId: string; build: proc(client: HarborClient): HttpRequest;
                     done: proc(read: PartRead) {.closure.}) =
  ## Starts a worker reading one part; `done` is called from `pump()`. A
  ## session id or a path that names nothing is refused from `pump()`,
  ## never inside the load.
  let client = clientOf(source.conn)
  var request, check: HttpRequest
  try:
    request = build(client)
    check = client.sessionReportRequest(sessionId)
  except HarborError as error:
    let reason = $route & ": " & error.msg
    let target = source
    source.refusedChanges.add proc() =
      target.logFailedRead(reason)
      done(PartRead(outcome: poFailed, reason: reason))
    return
  inc source.nextLoad
  let id = source.nextLoad
  source.pendingChanges[id] = done
  source.startWorker(LoadArgs(conn: source.conn, shared: source.shared,
    loadId: id, work: lwChanges, route: route, request: request, check: check))

method loadReviewRecord*(source: LiveDataSource; scope: ReviewScope;
                         done: ReviewCallback) =
  ## The session's branch (`GET /api/v1/sessions/{id}/changes`), with the
  ## plan not served: always an answer, the branch's record unavailable
  ## when it could not be read (`live_changes.reviewOf`).
  if source.closed:
    done(failure[TaskReview]("the live source is closed"))
    return
  let id = scope.sessionId
  source.readChangesPart(crChanges, id,
    proc(client: HarborClient): HttpRequest = client.sessionChangesRequest(id),
    proc(read: PartRead) = done(reviewOf(read)))

method loadChangeDiff*(source: LiveDataSource; sessionId: string;
                       base: string; done: SessionDiffCallback) =
  ## The session's changes from its start to its head
  ## (`GET /api/v1/sessions/{id}/diff`; the one base, `LiveBase`). Its head
  ## snapshot, when it names one, pins the session's file reads.
  if source.closed:
    done(failure[SessionDiff]("the live source is closed"))
    return
  let target = source
  source.readChangesPart(crDiff, sessionId,
    proc(client: HarborClient): HttpRequest = client.sessionDiffRequest(sessionId),
    proc(read: PartRead) =
      let answer = sessionDiffOf(read)
      if answer.ok:
        target.diffSnapshots[sessionId] = answer.value.snapshot.id
      done(answer))

method loadFileDiff*(source: LiveDataSource; sessionId, base, path: string;
                     done: FileDiffCallback) =
  ## One file's hunks (`GET /api/v1/sessions/{id}/diff/{path}`), at the head
  ## snapshot the session's diff named, or without one for an in-place
  ## session.
  if source.closed:
    done(failure[ChangedFile]("the live source is closed"))
    return
  let snapshot = source.diffSnapshots.getOrDefault(sessionId)
  source.readChangesPart(crFileDiff, sessionId,
    proc(client: HarborClient): HttpRequest =
      client.sessionFileDiffRequest(sessionId, path, snapshot),
    proc(read: PartRead) = done(fileDiffOf(read, path)))

method loadFileContent*(source: LiveDataSource; sessionId, path,
                        snapshotId: string; done: FileContentCallback) =
  ## One file whole (`GET /api/v1/sessions/{id}/files/content/{path}`), at
  ## `snapshotId`.
  if source.closed:
    done(failure[string]("the live source is closed"))
    return
  source.readChangesPart(crFileContent, sessionId,
    proc(client: HarborClient): HttpRequest =
      client.sessionFileContentRequest(sessionId, path, snapshotId),
    proc(read: PartRead) = done(fileContentOf(read)))

