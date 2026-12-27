## tests/support/fake_changes_server.nim -- a fake Agent Harbor server for
## the live source's reads of a session's changes (`test_live_changes`).
##
## Why a fake (each test that uses it repeats this in its header): a real
## server cannot be told to answer a capture still running, to lack a route,
## or to serve a branch record and a snapshot-backed diff for a session made
## in a test, and the cases need all of them on demand. It serves, in the
## REST server's shapes:
##
## - `GET /api/v1/sessions/{id}`, the session check;
## - `GET /api/v1/sessions/{id}/changes`, the branch record;
## - `GET /api/v1/sessions/{id}/diff`, the session's diff, its head at the
##   snapshot `HeadSnapshot`, after answering `capturingFirst` times `503`
##   with `code: inspection_in_progress` and `retryAfterSeconds: 0`;
## - `GET /api/v1/sessions/{id}/diff/{path}` and
##   `GET /api/v1/sessions/{id}/files/content/{path}`.
##
## A session other than `KnownSession` answers `404 Session Not Found` on
## every route, as the server does; any other path answers the server's
## fallback, `404` with `detail: API route not found` and the path as
## `instance`. `serveChanges` false drops the `/changes` route, as a server
## without it. Every request's path and query is recorded (`requested`).

import std/[asyncdispatch, asynchttpserver, atomics, json, locks, os, strutils, uri]
import nim_agent_harbor/testing/real_server

export atomics

const
  KnownSession* = "5ca1ab1e-0c01-4c00-8000-00000000c001"
  HeadSnapshot* = "snap-head-1"
  QueueDiff* = """diff --git a/src/relay/queue.py b/src/relay/queue.py
--- a/src/relay/queue.py
+++ b/src/relay/queue.py
@@ -1 +1,2 @@
 import collections
+LIMIT = 64
"""
  QueueText* = "import collections\nLIMIT = 64\n"

var
  stateLock: Lock
  requests: seq[string]        ## guarded by stateLock: `path?query` of each
  capturingLeft: int           ## guarded by stateLock
  stopServer: Atomic[bool]
  serveChanges*: Atomic[bool]

initLock(stateLock)

proc problem(title, detail: string; status: int): string =
  $(%*{"type": "https://docs.example.com/errors/not-found", "title": title,
       "status": status, "detail": detail})

proc handle(req: Request) {.async, gcsafe.} =
  {.cast(gcsafe).}:
    let path = req.url.path
    let json = newHttpHeaders([("Content-Type", "application/problem+json")])
    withLock stateLock:
      requests.add path & (if req.url.query.len > 0: "?" & req.url.query else: "")
    const prefix = "/api/v1/sessions/"
    if req.reqMethod != HttpGet or not path.startsWith(prefix):
      await req.respond(Http404, $(%*{"type": "about:blank", "title": "Not Found",
        "status": 404, "detail": "API route not found", "instance": path}), json)
      return
    let rest = path[prefix.len .. ^1]
    let slash = rest.find('/')
    let session = decodeUrl(if slash < 0: rest else: rest[0 ..< slash], false)
    let route = if slash < 0: "" else: rest[slash .. ^1]
    if session != KnownSession:
      await req.respond(Http404, problem("Session Not Found",
        "Session with ID '" & session & "' not found", 404), json)
      return
    if route == "":
      await req.respond(Http200, $(%*{"id": session, "status": "running"}), json)
    elif route == "/changes" and serveChanges.load:
      await req.respond(Http200, $(%*{"repo": "relay", "branch": "relay-backpressure",
        "sessionId": session, "sessionAlias": "relay-fix", "stage": "working",
        "record": {"spec_files": [], "test_files": [], "other_files": [],
          "implementation_files": [
            {"path": "src/relay/queue.py", "status": "modified", "category": "implementation"},
            {"path": "src/relay/limits.py", "status": "added", "category": "implementation"}]},
        "byMilestone": [], "byCommit": [{"key": "1a2b3c4", "label": "bound the queue",
          "kind": "commit", "record": {}}]}), json)
    elif route == "/diff":
      var capturing = false
      withLock stateLock:
        if capturingLeft > 0:
          dec capturingLeft
          capturing = true
      if capturing:
        await req.respond(Http503, $(%*{"type": "https://docs.example.com/errors/inspection-in-progress",
          "title": "Inspection In Progress", "status": 503,
          "detail": "the session's changes are still being captured",
          "code": "inspection_in_progress", "retryAfterSeconds": 0}), json)
      else:
        await req.respond(Http200, $(%*{"subject": {"id": session},
          "from": {"kind": "snapshot", "id": "snap-start", "contentId": "ah1s:start"},
          "to": {"kind": "snapshot", "id": HeadSnapshot, "contentId": "ah1s:head"},
          "diff": QueueDiff, "stat": "", "filesChanged": 1, "linesAdded": 1,
          "linesRemoved": 0, "files": []}), json)
    elif route == "/diff/src/relay/queue.py":
      await req.respond(Http200, $(%*{"path": "src/relay/queue.py", "status": "modified",
        "diff": QueueDiff, "linesAdded": 1, "linesRemoved": 0, "binary": false,
        "contextLines": 3, "sessionId": session}), json)
    elif route == "/files/content/src/relay/queue.py":
      await req.respond(Http200, QueueText,
        newHttpHeaders([("Content-Type", "application/octet-stream")]))
    elif route.startsWith("/diff/") or route.startsWith("/files/content/"):
      await req.respond(Http404, problem("Not Found", "no such file in the session", 404), json)
    else:
      await req.respond(Http404, $(%*{"type": "about:blank", "title": "Not Found",
        "status": 404, "detail": "API route not found", "instance": path}), json)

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

type FakeChanges* = object
  port: Port
  thread: ref Thread[Port]

proc startFakeChanges*(capturingFirst = 0): FakeChanges =
  ## Starts the server on a free port of 127.0.0.1; its `/diff` answers
  ## `capturingFirst` times that the capture is still running first.
  withLock stateLock:
    requests = @[]
    capturingLeft = capturingFirst
  stopServer.store(false)
  serveChanges.store(true)
  result.port = freePort()
  new result.thread
  createThread(result.thread[], serve, result.port)
  sleep(100)

proc stop*(fake: FakeChanges) =
  stopServer.store(true)
  joinThread(fake.thread[])

proc baseUrl*(fake: FakeChanges): string = "http://127.0.0.1:" & $fake.port.int

proc requested*(): seq[string] =
  ## Each request's `path?query`, in the order the server took them.
  withLock stateLock: result = requests
