## tests/support/fake_session_server.nim -- a fake Agent Harbor server for
## one session's activity (`test_live_session_activity`): its status, its
## history, its event stream and the lifecycle feed.
##
## Why a fake (the test that uses it repeats this in its header): the case it
## serves is a session in a final state that leaves it, which a real server
## does when an ended session is resumed, and no probe session can be
## resumed: `ah server`'s probe tasks fail before their agent starts. The fake
## serves the routes `LiveDataSource` reads for a session in the shapes a real
## `ah` 0.6.17 answered them (measured 2026-11-28): `GET
## /api/v1/sessions/{id}` (`status`), `GET /api/v1/sessions/{id}/events/
## history` (`events` newest first, `total_count`, `has_more`,
## `oldest_timestamp`), `GET /api/v1/sessions/{id}/events` (the session's
## events first, the first without an id, then each one appended, as SSE
## frames of event `session`) and `GET /api/v1/session-lifecycle/events`
## (`lifecycle` frames). The test changes the session's state through it
## (`setStatus`, `appendEvent`) and counts the streams opened
## (`streamsOpened`). It can hold events back until the session's history
## has been read (`appendAfterHistoryRead`), the moment a real server's
## trailing terminal events land in (measured 2026-11-29: `ah` 0.6.17 wrote a
## probe session's `status: failed` three times, the last about 96 ms after
## the first). Every other route answers 404.

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks,
            os, strutils]
import nim_agent_harbor/testing/real_server

export atomics

const SessionId* = "5e55-10fe-0000-0000-000000000001"

var
  stateLock: Lock
  status: string                ## guarded by stateLock
  events: seq[JsonNode]         ## guarded by stateLock, oldest first
  lifecycle: seq[string]        ## guarded by stateLock: frames to send
  streams: int                  ## guarded by stateLock: event streams opened
  afterHistory: seq[JsonNode]   ## guarded by stateLock: appended once the
                                ## next history read is answered
  afterCount: seq[JsonNode]     ## guarded by stateLock: appended once the
                                ## next count read is answered
  stopServer: Atomic[bool]

initLock(stateLock)

proc sseChunk(frame: string): string =
  ## One frame as one chunk of a chunked response body.
  toHex(frame.len).strip(chars = {'0'}, trailing = false) & "\r\n" & frame & "\r\n"

proc startStream(req: Request) {.async.} =
  await req.client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n")

proc keepOpen(req: Request; framesFrom: proc(sent: int): seq[string];
              sentAtStart: int) {.async.} =
  ## Sends what `framesFrom` adds after `sentAtStart`, with a comment line in
  ## each half second of silence (a quiet stream the source keeps open),
  ## until the server stops or the client leaves.
  var sent = sentAtStart
  var quietMs = 0
  while not stopServer.load and not req.client.isClosed:
    let next = framesFrom(sent)
    for frame in next:
      await req.client.send(sseChunk(frame))
      inc sent
    if next.len > 0: quietMs = 0
    elif quietMs >= 500:
      await req.client.send(sseChunk(":keepalive\n\n"))
      quietMs = 0
    await sleepAsync(10)
    quietMs += 10

proc eventFrame(i: int; event: JsonNode): string =
  ## Event `i` (0-based) of the session as its stream frames it: the first
  ## without an id, every later one with its place.
  "event: session\n" & (if i == 0: "" else: "id: " & $i & "\n") &
    "data: " & $event & "\n\n"

proc eventsFrom(at: int): seq[string] =
  ## The session's event frames from place `at` on.
  withLock stateLock:
    for i in at ..< events.len: result.add eventFrame(i, events[i])

proc lifecycleFrom(at: int): seq[string] =
  ## The lifecycle frames from place `at` on.
  withLock stateLock:
    for i in at ..< lifecycle.len: result.add lifecycle[i]

proc handle(req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    let path = req.url.path
    let json = newHttpHeaders([("Content-Type", "application/json")])
    let session = "/api/v1/sessions/" & SessionId
    if req.reqMethod == HttpGet and path == session:
      var body: string
      withLock stateLock: body = $(%*{"id": SessionId, "status": status})
      await req.respond(Http200, body, json)
    elif req.reqMethod == HttpGet and path == session & "/events/history":
      var body: JsonNode
      withLock stateLock:
        var page = newJArray()
        for i in countdown(events.high, 0): page.add events[i]
        let oldest = if events.len > 0: events[0]{"timestamp"}.getBiggestInt(0) else: 0
        body = %*{"events": page, "total_count": events.len, "has_more": false,
                  "oldest_timestamp": oldest}
      await req.respond(Http200, $body, json)
      # After a read of the history itself, or of its count (`limit=1`).
      let countRead = "limit=1" in req.url.query.split('&')
      withLock stateLock:
        if countRead:
          for event in afterCount: events.add event
          afterCount = @[]
        else:
          for event in afterHistory: events.add event
          afterHistory = @[]
    elif req.reqMethod == HttpGet and path == session & "/events":
      withLock stateLock: inc streams
      await req.startStream()
      var sent: int
      var first: seq[string]
      withLock stateLock:
        for i, event in events: first.add eventFrame(i, event)
        sent = events.len
      for frame in first: await req.client.send(sseChunk(frame))
      await req.keepOpen(eventsFrom, sent)
    elif req.reqMethod == HttpGet and path == "/api/v1/session-lifecycle/events":
      await req.startStream()
      var sent: int
      withLock stateLock: sent = lifecycle.len
      await req.keepOpen(lifecycleFrom, sent)
    else:
      await req.respond(Http404, "{\"status\":404,\"detail\":\"API route not found\"}", json)

proc serve(port: Port) {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    server.listen(port, "127.0.0.1")
    var accepting: Future[void]
    while not stopServer.load:
      if accepting.isNil or accepting.finished:
        accepting = server.acceptRequest(handle)
      try: poll(10)
      except ValueError: discard   # nothing pending
    server.close()

type FakeSessionServer* = object
  port: Port
  thread: ref Thread[Port]

proc startFakeSession*(initialStatus: string;
                       initialEvents: seq[JsonNode]): FakeSessionServer =
  ## A fake serving one session (`SessionId`) in `initialStatus` with
  ## `initialEvents`, oldest first.
  withLock stateLock:
    status = initialStatus
    events = initialEvents
    lifecycle = @[]
    streams = 0
    afterHistory = @[]
    afterCount = @[]
  stopServer.store(false)
  result.port = freePort()
  new result.thread
  createThread(result.thread[], serve, result.port)
  sleep(100)

proc stop*(fake: FakeSessionServer) =
  stopServer.store(true)
  joinThread(fake.thread[])

proc baseUrl*(fake: FakeSessionServer): string =
  "http://127.0.0.1:" & $fake.port.int

proc setStatus*(newStatus: string) =
  ## The session moves to `newStatus`, and the lifecycle feed says so.
  withLock stateLock:
    let previous = status
    status = newStatus
    lifecycle.add "event: lifecycle\nid: " & $(lifecycle.len + 1) &
      "\ndata: " & $(%*{"kind": "session_status_changed", "sessionId": SessionId,
                        "status": newStatus, "previousStatus": previous}) & "\n\n"

proc appendEvent*(event: JsonNode) =
  ## One more event of the session: in its history, and on its open streams.
  withLock stateLock: events.add event

proc streamsOpened*(): int =
  ## The session's event streams opened so far.
  withLock stateLock: result = streams

proc appendAfterHistoryRead*(event: JsonNode) =
  ## One more event of the session, appended once the next read of its
  ## history (not of its count) has been answered: an event the client's
  ## history read missed.
  withLock stateLock: afterHistory.add event

proc appendAfterCountRead*(event: JsonNode) =
  ## One more event of the session, appended once the next read of its count
  ## (`limit=1`) has been answered: the history read after it then holds
  ## more events than the count said.
  withLock stateLock: afterCount.add event
