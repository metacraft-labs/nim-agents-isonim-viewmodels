## tests/support/fake_inbox_server.nim -- a fake Agent Harbor server for the
## inbox's tests (`test_live_inbox`, `test_node_follower_inbox`).
##
## Why a fake (each test that uses it repeats this in its header): no Agent
## Harbor build serves the inbox stream or the cursor routes yet (`ah` 0.6.17
## answers both 404), so nothing real can answer a press. It serves
## `GET /api/v1/inbox?cursor=`, `GET /api/v1/inbox/events` and
## `POST /api/v1/inbox/cursors/{name}/next|prev` in the REST contract's
## shapes, keeping the cursor by nim-agents' rules (`walkNext`, `walkPrev`,
## `aheadOf`). It holds a post back on request (`holdPosts`), the only way to
## show a press that does not wait for its answer, and can refuse the stream
## (`serveStream`), as a server without it does. Its cursor and `ahead` shapes
## are the published contract's (`InboxCursorPosition`, `InboxCursorAhead`). The tests move to a
## real server when one serves the routes.
##
## For the transports' writes it also takes a session's stop
## (`POST /api/v1/sessions/{id}/stop`), answering it with an empty object or
## with the status and body a test sets (`answerStops`, a 5xx or a refusal)
## and keeping the `Idempotency-Key` each came with (`actionKeysSeen`), and
## can leave a stop unanswered (`holdActions`): what shows the key a write
## carried, and a write whose answer never comes back or says nothing of
## whether it was applied, without a server that reports the key or answers
## so on request.

import std/[asyncdispatch, asynchttpserver, asyncnet, atomics, json, locks,
            net, os, strutils]
import nim_agent_harbor/testing/real_server
import nim_agents/agent_harbor/[inbox, inbox_cursor]

export atomics


const
  Ids* = ["item-a", "item-b", "item-c"]
  Epoch = "e1"

var
  stateLock: Lock
  cursor: InboxCursor          ## guarded by stateLock
  version: int64               ## guarded by stateLock
  frames: seq[string]          ## guarded by stateLock: `changed` frames sent
  postBodies: seq[string]      ## guarded by stateLock
  inboxReads: int              ## guarded by stateLock: reads answered
  actionKeys: seq[string]      ## guarded by stateLock: each stop's
                               ## `Idempotency-Key` ("" for none)
  stopAnswer: tuple[status: int, body, contentType: string]
    ## guarded by stateLock: what a stop is answered with (status 0: 200 `{}`)
  holdPosts*: Atomic[bool]
  holdActions*: Atomic[bool]
    ## True: a stop is never answered (until the fake stops).
  stopServer*: Atomic[bool]
  serveStream*: Atomic[bool]
    ## False: `GET /api/v1/inbox/events` answers 404, as `ah` 0.6.17 does.

initLock(stateLock)

proc order(): seq[InboxItemRef] =
  for id in Ids: result.add InboxItemRef(id: id)

proc itemJson(id: string): JsonNode =
  let at = Ids.find(id)
  %*{"id": id, "kind": "blocked_question",
     "session": {"id": "s-" & id, "title": "Session " & id, "host": "host-a",
                 "agent": "Claude", "status": "running", "label": "Session " & id},
     "priority": "normal", "effectivePriority": "normal", "position": at + 1,
     "explanation": "Normal priority", "enteredAt": "2026-11-27T08:01:00Z",
     "question": "Which?"}

proc refsJson(refs: seq[InboxItemRef]): JsonNode =
  result = newJArray()
  for r in refs: result.add %r.id

proc aheadJson(): JsonNode =
  let ahead = aheadOf(order(), cursor, AheadDepth, version)
  %*{"next": refsJson(ahead.next), "prev": refsJson(ahead.prev), "basedOn": version}

proc itemIdJson(): JsonNode =
  if cursor.current.isNone: newJNull() else: %cursor.current.id

proc readJson(): JsonNode =
  var items = newJArray()
  for id in Ids: items.add itemJson(id)
  %*{"items": items, "generatedAt": "2026-11-27T08:05:00Z",
     "cursor": {"name": "default", "itemId": itemIdJson(),
                "visitedDepth": cursor.visited.len, "cursorVersion": version,
                "ahead": aheadJson()}}

proc sseChunk(frame: string): string =
  ## One frame as one chunk of a chunked response body.
  toHex(frame.len).strip(chars = {'0'}, trailing = false) & "\r\n" & frame & "\r\n"

proc handle(req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    let path = req.url.path
    let json = newHttpHeaders([("Content-Type", "application/json")])
    if req.reqMethod == HttpGet and path == "/api/v1/inbox":
      var body: string
      withLock stateLock:
        body = $readJson()
        inc inboxReads
      await req.respond(Http200, body, json)
    elif req.reqMethod == HttpGet and path == "/api/v1/inbox/events" and serveStream.load:
      await req.client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
        "Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n")
      await req.client.send(sseChunk("event: resync\nid: " & Epoch &
        ":0\ndata: {\"reason\":\"connected\"}\n\n"))
      var sent: int
      withLock stateLock: sent = frames.len
      var quietMs = 0
      while not stopServer.load and not req.client.isClosed:
        var next: seq[string]
        withLock stateLock:
          if sent < frames.len: next = frames[sent .. ^1]
        for frame in next:
          await req.client.send(sseChunk(frame))
          inc sent
        # A comment line every half second of silence, as a server keeps a
        # quiet stream open, so the source's 2 s read deadline never ends
        # it and a reconnect's resync never lands in the middle of a case.
        if next.len > 0: quietMs = 0
        elif quietMs >= 500:
          await req.client.send(sseChunk(":keepalive\n\n"))
          quietMs = 0
        await sleepAsync(10)
        quietMs += 10
    elif req.reqMethod == HttpPost and path.startsWith("/api/v1/inbox/cursors/default/"):
      withLock stateLock: postBodies.add req.body
      while holdPosts.load and not stopServer.load:
        await sleepAsync(5)
      var answer: JsonNode
      withLock stateLock:
        let moved =
          if path.endsWith("/next"): walkNext(order(), cursor).moved
          else: walkPrev(order(), cursor).moved
        if moved: inc version
        answer = %*{"item": (if cursor.current.isNone: newJNull()
                             else: itemJson(cursor.current.id)),
                    "visitedDepth": cursor.visited.len, "cursorVersion": version,
                    "ahead": aheadJson()}
        if moved:
          let data = %*{"reasons": ["cursor"], "cursors": [{"name": "default",
            "itemId": itemIdJson(), "visitedDepth": cursor.visited.len,
            "cursorVersion": version, "ahead": aheadJson()}]}
          frames.add "event: changed\nid: " & Epoch & ":" & $(frames.len + 1) &
            "\ndata: " & $data & "\n\n"
      await req.respond(Http200, $answer, json)
    elif req.reqMethod == HttpPost and path.startsWith("/api/v1/sessions/") and
        path.endsWith("/stop"):
      let key = if req.headers.hasKey("Idempotency-Key"):
                  toString(req.headers["Idempotency-Key"])
                else: ""
      withLock stateLock: actionKeys.add key
      while holdActions.load and not stopServer.load:
        await sleepAsync(5)
      if stopServer.load: return
      var answer: tuple[status: int, body, contentType: string]
      withLock stateLock: answer = stopAnswer
      if answer.status == 0:
        await req.respond(Http200, "{}", json)
      else:
        await req.respond(HttpCode(answer.status), answer.body,
                          newHttpHeaders([("Content-Type", answer.contentType)]))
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

type FakeHarbor* = object
  port: Port
  thread: ref Thread[Port]

proc startFake*(): FakeHarbor =
  withLock stateLock:
    cursor = InboxCursor()
    version = 0
    frames = @[]
    postBodies = @[]
    inboxReads = 0
    actionKeys = @[]
    stopAnswer = (0, "", "")
  holdPosts.store(false)
  holdActions.store(false)
  stopServer.store(false)
  serveStream.store(true)
  result.port = freePort()
  new result.thread
  createThread(result.thread[], serve, result.port)
  sleep(100)

proc stop*(fake: FakeHarbor) =
  stopServer.store(true)
  joinThread(fake.thread[])

proc baseUrl*(fake: FakeHarbor): string = "http://127.0.0.1:" & $fake.port.int

proc readsAnswered*(): int =
  withLock stateLock: result = inboxReads

proc posted*(): seq[JsonNode] =
  withLock stateLock:
    for body in postBodies: result.add parseJson(body)

proc actionKeysSeen*(): seq[string] =
  ## The `Idempotency-Key` of each stop received, in order ("" for none).
  withLock stateLock: result = actionKeys

proc answerStops*(status: int; body = ""; contentType = "application/json") =
  ## Every stop received from now on is answered with `status` and `body`
  ## (`status` 0: `200 {}`, as at the start).
  withLock stateLock: stopAnswer = (status, body, contentType)
