## The sessions a data source follows, on the side that delivers them: what
## each session's follow has read, the loads waiting for it, and the resets
## scoped to it. Shared by every source that follows sessions' events
## (`live_source.LiveDataSource`, on its host thread; `host_fed_source.
## HostFedDataSource`, in a window its host feeds), so they deliver a
## session the same way:
##
## - The follow first says the session's count (the history's
##   `total_count`): `count`. A session that cannot be read answers its
##   loads (`missing` when the server does not know it) and is dropped.
## - Then its events, oldest first: `frame`. The first `count` of them are
##   the session's history, which answers the loads waiting for it
##   (`readyLoads`, all the events read so far); every later one is an
##   `ffEvent` frame numbered by its place in the session, so a timeline
##   skips none and doubles none.
## - A follow that reads the session again from its start (its stream
##   reconnected and the count changed) says so with `again`: what was read
##   is dropped, and only that session's views are told to load again
##   (`subscribeResets`); the strip and the other views have their own feed.
## - A session in a final state is read once and not followed live: `done`.
## - Each session's connection state (`connection`, the seam's
##   `SessionConnection`) follows from the same bookkeeping, and each change
##   of it is delivered to that session's subscribers
##   (`subscribeConnection`): `connecting` from the load until a connection
##   delivers, `connected`, `reconnecting` after a connection ended or
##   failed (or a session read once in a final state left it) until the
##   next delivers, `disconnected` for a session not followed or read once
##   in a final state (and for one the server does not know), `error` for
##   one whose events could not be read, until it is loaded again.
##
## The sources own the follows themselves (worker threads, a host's
## requests); this is the bookkeeping. Pure: native and JavaScript.

import std/[json, sets, strutils, tables, times]
import nim_agents/agent_harbor/[fleet_fold, fleet_records]
import ./data_source

const
  SessionStreamResetReason* = "a session's event stream reconnected"
    ## In the reason of the reset a source sends when a followed session's
    ## stream reconnects and the session is read again from its start.

  FinalStatuses = {fsCompleted, fsFinished, fsReclaimed, fsStopped,
                   fsFailed, fsCancelled}
    ## The states a session does not leave by itself: nothing more happens in
    ## it unless it is resumed, which the lifecycle feed says.

const DefaultFinalSettleMs* = 5_000
  ## How long after a final session's newest event its stream stays open for
  ## the events a server still writes then: `ah` 0.6.17 wrote a session's
  ## `status: failed` three times, the last about 96 ms after the first
  ## (measured 2026-11-29).

proc settleUntil*(events: openArray[string]; settleMs: int;
                  nowMs: int64): int64 =
  ## The moment a final session's stream stays open until, for the events a
  ## server still writes after its terminal status: `settleMs` after its
  ## newest event (each event's JSON `timestamp`, in milliseconds), and never
  ## later than `settleMs` from `nowMs`, so a clock ahead of ours cannot
  ## stretch it. 0 when there is no window: `settleMs` is 0, or no event
  ## carries a timestamp.
  if settleMs <= 0: return 0
  var newest = 0'i64
  for data in events:
    try:
      let at = parseJson(data){"timestamp"}.getBiggestInt(0)
      if at > newest: newest = at
    except CatchableError:
      discard
  if newest <= 0: return 0
  min(newest, nowMs) + settleMs

proc isFinal*(status: string): bool =
  ## Whether `status` is a state a session does not leave by itself.
  parseFleetStatus(status) in FinalStatuses

type
  FollowedSession = object
    total: int
      ## The history's `total_count` (-1 until the follow has said it).
    events: seq[JsonNode]
      ## Every event read, oldest first: the history, then what followed.
    waiting: seq[EventsCallback]
      ## Loads waiting for the history to be read.
    connected: bool
      ## The current connection has delivered.
    error: string
      ## Why the last connection ended ("" while none has).
    connections: int
      ## The stream connections the follow opened.
    reconnecting: bool
      ## A connection ended or failed, a later one was opened before one
      ## delivered, or the session left a final state: the follow opens the
      ## next connection. Cleared when a connection delivers.
    final: bool
      ## Read once in a final state, not followed live.

  SessionFollows* = object
    ## The followed sessions, by id, and each session's reset subscribers
    ## (kept apart: a view may subscribe before the session is followed).
    sessions: Table[string, FollowedSession]
    resets: Table[string, Subscribers[StreamReset]]
    unreadable: HashSet[string]
      ## Sessions dropped because their events could not be read (a refused
      ## count), `error` until they are loaded again.
    connectionSubscribers: Table[string, Subscribers[SessionConnection]]
      ## Each session's connection subscribers (kept apart, as the resets).

  CountOutcome* = object
    ## What a count did: `dropped` when the session could not be read, with
    ## the loads it answers and the answer.
    dropped*: bool
    waiting*: seq[EventsCallback]
    answer*: DataResult[SessionEventHistory]

proc nowMs(): int64 = int64(epochTime() * 1000)

proc follows*(f: SessionFollows; id: string): bool =
  ## Whether session `id` is followed (loaded, and not unfollowed or found
  ## unreadable since).
  f.sessions.hasKey(id)

proc followedLive*(f: SessionFollows; id: string): bool =
  ## Whether session `id` is followed live (not read once in a final state).
  f.sessions.hasKey(id) and not f.sessions[id].final

proc isRead*(f: SessionFollows; id: string): bool =
  ## Whether session `id` was read once in a final state.
  f.sessions.hasKey(id) and f.sessions[id].final

proc connections*(f: SessionFollows; id: string): int =
  ## The stream connections opened for session `id`.
  if f.sessions.hasKey(id): f.sessions[id].connections else: 0

proc held*(f: SessionFollows; id: string): int =
  ## The events of session `id` read so far.
  if f.sessions.hasKey(id): f.sessions[id].events.len else: 0

proc ids*(f: SessionFollows): seq[string] =
  for id in f.sessions.keys: result.add id

proc connection*(f: SessionFollows; id: string): SessionConnection =
  ## The state of the connection for session `id`'s events (see the module
  ## comment).
  if f.sessions.hasKey(id):
    let s = f.sessions[id]
    if s.final: scDisconnected
    elif s.connected: scConnected
    elif s.reconnecting: scReconnecting
    else: scConnecting
  elif id in f.unreadable: scError
  else: scDisconnected

proc subscribeConnection*(f: var SessionFollows; id: string;
    callback: FeedCallback[SessionConnection]): Subscription[SessionConnection] =
  ## Told each time session `id`'s connection state changes: the new state.
  f.connectionSubscribers.mgetOrPut(id,
    Subscribers[SessionConnection]()).subscribe(callback)

proc tell(f: SessionFollows; id: string; before: SessionConnection) =
  ## Delivers session `id`'s state to its subscribers when it is no longer
  ## `before`. Delivered through a copy of the subscribers: a subscriber that
  ## subscribes or loads during the delivery cannot move the table being
  ## read.
  let now = f.connection(id)
  if now == before or not f.connectionSubscribers.hasKey(id): return
  var subscribers = f.connectionSubscribers[id]
  discard subscribers.broadcast(success(now))

proc start*(f: var SessionFollows; id: string; done: EventsCallback): bool =
  ## A load of session `id`: true when the session was not followed (the
  ## source starts following it now); its answer waits for the history.
  if f.sessions.hasKey(id):
    f.sessions[id].waiting.add done
    return false
  let before = f.connection(id)
  f.unreadable.excl id
  f.sessions[id] = FollowedSession(total: -1, waiting: @[done])
  f.tell(id, before)
  true

proc stop*(f: var SessionFollows; id: string) =
  ## Forgets session `id`; its loads still waiting are not answered.
  let before = f.connection(id)
  f.sessions.del(id)
  f.tell(id, before)

proc count*(f: var SessionFollows; id: string; ok, missing: bool;
            text: string): CountOutcome =
  ## The follow's count for session `id` (`text`), or why it cannot be read.
  if not f.sessions.hasKey(id): return
  if not ok:
    result.dropped = true
    result.waiting = f.sessions[id].waiting
    result.answer =
      if missing:
        missingResult[SessionEventHistory]("Agent Harbor has no session " &
          id & ": " & text)
      else:
        failure[SessionEventHistory](text)
    let before = f.connection(id)
    f.sessions.del(id)
    # Unknown to the server: nothing to connect to. Refused: an error.
    if not missing: f.unreadable.incl id
    f.tell(id, before)
    return
  try:
    f.sessions[id].total = max(0, parseInt(text))
  except ValueError:
    f.sessions[id].total = 0

proc eventOf(data: string): JsonNode =
  ## An event as the server sent it; an unreadable one still takes its place
  ## in the session, so the numbering stays the server's.
  try:
    result = parseJson(data)
    if result.isNil: result = %*{"type": "unreadable", "data": data}
  except:
    # A bare `except`: on the JavaScript backend `parseJson` throws the
    # engine's own `SyntaxError`, which no Nim exception type catches.
    result = %*{"type": "unreadable", "data": data}

proc frame*(f: var SessionFollows; id, data: string;
            live: var FleetFrame): bool =
  ## One event of session `id`: part of the history the loads wait for, or,
  ## after it, `live`, an `ffEvent` frame numbered by its place in the
  ## session (true then: the source delivers it to its frame subscribers).
  if not f.sessions.hasKey(id): return false
  let event = eventOf(data)
  f.sessions[id].events.add event
  let total = f.sessions[id].total
  let place = f.sessions[id].events.len
  # Delivered even while another load of the session waits: the views that
  # follow it already need it, and a view still loading holds it and skips
  # it if its history turns out to hold it too (by its ordinal).
  if total >= 0 and place > total:
    live = eventFrame(id, event, ordinal = place, atMs = nowMs())
    return true
  false

proc again*(f: var SessionFollows; id, countText: string) =
  ## Session `id` is read again from its start: what was read is dropped,
  ## the new count marks where the new history ends, and that session's
  ## views are told to load again.
  if not f.sessions.hasKey(id): return
  f.sessions[id].events = @[]
  try:
    f.sessions[id].total = max(0, parseInt(countText))
  except ValueError:
    f.sessions[id].total = 0
  if f.resets.hasKey(id):
    discard f.resets[id].broadcast(success(StreamReset(atMs: nowMs(),
      reason: SessionStreamResetReason & " (session " & id &
        "); its events are read again from its start")))

proc done*(f: var SessionFollows; id: string) =
  ## Session `id` was read once in a final state and is not followed live.
  if not f.sessions.hasKey(id): return
  let before = f.connection(id)
  f.sessions[id].final = true
  f.sessions[id].connected = false
  f.tell(id, before)

proc resumed*(f: var SessionFollows; id: string) =
  ## Session `id`, read once in a final state, is followed live again: it
  ## reconnects.
  if not f.sessions.hasKey(id): return
  let before = f.connection(id)
  f.sessions[id].final = false
  f.sessions[id].connected = false
  f.sessions[id].reconnecting = true
  f.tell(id, before)

proc connecting*(f: var SessionFollows; id: string) =
  ## A connection for session `id` is being opened: the previous one, if
  ## any, no longer delivers.
  if not f.sessions.hasKey(id): return
  let before = f.connection(id)
  if f.sessions[id].connections > 0: f.sessions[id].reconnecting = true
  inc f.sessions[id].connections
  f.sessions[id].connected = false
  f.tell(id, before)

proc connected*(f: var SessionFollows; id: string) =
  if not f.sessions.hasKey(id): return
  let before = f.connection(id)
  f.sessions[id].connected = true
  f.sessions[id].reconnecting = false
  f.sessions[id].error = ""
  f.tell(id, before)

proc disconnected*(f: var SessionFollows; id, why: string) =
  if not f.sessions.hasKey(id): return
  let before = f.connection(id)
  f.sessions[id].connected = false
  f.sessions[id].reconnecting = true
  f.sessions[id].error = why
  f.tell(id, before)

proc readyLoads*(f: var SessionFollows):
    seq[tuple[waiting: seq[EventsCallback], history: SessionEventHistory]] =
  ## The loads whose session's history has been read, with every event read
  ## so far, oldest first; each is taken off the session. The source answers
  ## them on its own turn, so no load answers inside the load call.
  for id, s in f.sessions.mpairs:
    if s.waiting.len == 0 or s.total < 0 or s.events.len < s.total: continue
    result.add (s.waiting, historyOf(id, s.events))
    s.waiting = @[]

proc subscribeResets*(f: var SessionFollows; id: string;
                      callback: FeedCallback[StreamReset]): Subscription[StreamReset] =
  ## Told when session `id` is read again from its start.
  f.resets.mgetOrPut(id, Subscribers[StreamReset]()).subscribe(callback)

proc clear*(f: var SessionFollows) =
  ## Forgets every session and ends every subscription (the source closed).
  ## Each session subscriber whose session was in another state is told
  ## first that it is disconnected; nothing is delivered after, and every
  ## handle reads inactive.
  var before: seq[(string, SessionConnection)]
  for id in f.connectionSubscribers.keys: before.add (id, f.connection(id))
  f.sessions.clear()
  f.unreadable.clear()
  for (id, state) in before: f.tell(id, state)
  # Each subscription is ended, not only forgotten, so its handle reads
  # inactive; a subscriber that cancelled its own in the delivery above is
  # ended twice, which `cancel` allows.
  for subscribers in f.resets.mvalues: subscribers.endAll()
  for subscribers in f.connectionSubscribers.mvalues: subscribers.endAll()
  f.resets.clear()
  f.connectionSubscribers.clear()
