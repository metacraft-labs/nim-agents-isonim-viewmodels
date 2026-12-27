## How the live source reads a session's changes (`live_changes.nim`): the
## answer rules in their order, the session check that decides what a 404
## means, the bound on reading a part again while the server still captures
## it, and what the panel gets from each answer.
##
## Test doubles, and why each is justified:
##
## - `FakeIo`, a `ChangesIo` that answers each request from the replies the
##   test queued for its URL, and waits on no clock: the rules are decided
##   by status, body and headers alone, and the re-read bound by how many
##   times the part answers `503` and whether the reader still waits. A
##   real server answers neither a route it lacks nor a capture still
##   running on demand. The answers are the server's own shapes, written out
##   by hand from agent-harbor's REST server (its problem bodies, its
##   `API route not found` fallback and its `inspection_in_progress` 503).
## - The requests are built by nim-agent-harbor's client over a transport
##   that is never called: only the request a read would send is used.
## - The fake changes server (`support/fake_changes_server.nim`) for the
##   live source's own reads, end to end through a Changes panel: a real
##   server cannot be told to answer a capture still running, to lack a
##   route, or to serve a branch record and a snapshot-backed diff for a
##   session made in a test, and these cases need each on demand. It binds
##   127.0.0.1 only.
##
## Expected values are written out by hand.

import std/[json, monotimes, options, os, sequtils, strutils, tables, times, unittest]
import nim_everywhere
import nim_agent_harbor
import nim_agents/agent_harbor/[change_diff, review_record]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/[data_source, live_changes, live_source]
import ./support/fake_changes_server

const
  Base = "http://127.0.0.1:18082"
  Session = "5ca1ab1e-0c01-4c00-8000-00000000c001"
  SessionPath = "/api/v1/sessions/" & Session

type FakeIo = ref object
  replies: Table[string, seq[Reply]]
  sent: seq[string]       ## each URL sent, in order
  waits: seq[int]         ## each wait asked for, in ms
  stopAfter: int          ## the reader stops waiting after this many waits (-1: never)
  logged: seq[string]

proc newFakeIo(): FakeIo = FakeIo(stopAfter: -1)

proc queue(io: FakeIo; url: string; replies: varargs[Reply]) =
  for r in replies: io.replies.mgetOrPut(url, @[]).add r

proc ioOf(fake: FakeIo): ChangesIo =
  ChangesIo(
    send: proc(request: HttpRequest): Reply =
      fake.sent.add request.url
      let queued = fake.replies.getOrDefault(request.url)
      doAssert queued.len > 0, "nothing queued for " & request.url
      result = queued[0]
      if queued.len > 1: fake.replies[request.url] = queued[1 .. ^1],
    wait: proc(ms: int): bool =
      fake.waits.add ms
      fake.stopAfter < 0 or fake.waits.len <= fake.stopAfter,
    log: proc(line: string) = fake.logged.add line)

proc answer(status: int; body = ""; headers: seq[HttpHeader] = @[]): Reply =
  Reply(answered: true, response: HttpResponse(status: status, headers: headers, body: body))

proc noAnswer(why: string): Reply = Reply(answered: false, failure: why)

proc problem(title, detail: string; status = 404): string =
  $(%*{"type": "https://docs.example.com/errors/not-found", "title": title,
       "status": status, "detail": detail})

proc routeNotFound(path: string): string =
  ## The server's fallback for a path under `/api` that no route serves.
  $(%*{"type": "about:blank", "title": "Not Found", "status": 404,
       "detail": "API route not found", "instance": path})

proc capturing(seconds: int): string =
  $(%*{"type": "https://docs.example.com/errors/inspection-in-progress",
       "title": "Inspection In Progress", "status": 503,
       "detail": "the session's changes are still being captured",
       "code": "inspection_in_progress", "retryAfterSeconds": seconds})

let sessionNotFound = problem("Session Not Found", "Session with ID '" & Session & "' not found")

let client = newHarborClient(Base, proc(request: HttpRequest): HttpResponse =
  doAssert false, "the transport is never used"
  HttpResponse())
let check = client.sessionReportRequest(Session)
let changesReq = client.sessionChangesRequest(Session)
let diffReq = client.sessionDiffRequest(Session)
let fileReq = client.sessionFileDiffRequest(Session, "src/relay/queue.py")
let contentReq = client.sessionFileContentRequest(Session, "src/relay/queue.py")

proc read(fake: FakeIo; route: ChangesRoute; request: HttpRequest): PartRead =
  readPart(fake.ioOf, route, request, check)

const RelayDiff = """diff --git a/src/relay/buffer.py b/src/relay/backlog.py
similarity index 90%
rename from src/relay/buffer.py
rename to src/relay/backlog.py
--- a/src/relay/buffer.py
+++ b/src/relay/backlog.py
@@ -1,2 +1,2 @@
-class Buffer:
+class Backlog:
     pass
diff --git a/src/relay/queue.py b/src/relay/queue.py
--- a/src/relay/queue.py
+++ b/src/relay/queue.py
@@ -1 +1,2 @@
 import collections
+LIMIT = 64
"""

suite "the answer rules, in order":
  test "a path is the URL's, without its query":
    check pathOf(Base & SessionPath & "/diff/src/a.py?snapshotId=s1") ==
      SessionPath & "/diff/src/a.py"
    check pathOf("http://h") == "/"

  test "each answer's rule":
    let diffPath = SessionPath & "/diff"
    check ruleOf(crDiff, diffReq, noAnswer("timed out")) == rrNoAnswer
    check ruleOf(crDiff, diffReq, answer(503, capturing(5))) == rrCapturing
    check ruleOf(crDiff, diffReq, answer(503, problem("Service Unavailable", "busy", 503))) == rrOther
    check ruleOf(crDiff, diffReq, answer(404)) == rrPerhapsAbsent
    check ruleOf(crDiff, diffReq, answer(404, "<html>not found</html>")) == rrPerhapsAbsent
    check ruleOf(crDiff, diffReq, answer(404, routeNotFound(diffPath))) == rrPerhapsAbsent
    check ruleOf(crDiff, diffReq, answer(404, routeNotFound("/api/v1/other"))) == rrOther
    check ruleOf(crDiff, diffReq, answer(404, sessionNotFound)) == rrSessionNotFound
    check ruleOf(crDiff, diffReq, answer(200, "<html></html>")) == rrPerhapsAbsent
    check ruleOf(crDiff, diffReq, answer(200, "{}")) == rrServed
    check ruleOf(crDiff, diffReq, answer(500, problem("Internal", "boom", 500))) == rrOther
    check ruleOf(crFileContent, contentReq, answer(200, "plain text")) == rrServed
    check ruleOf(crFileDiff, fileReq, answer(404, problem("Not Found", "no such file"))) ==
      rrFileUnreadable

  test "a server without the route is never read as a file that cannot be read":
    let filePath = SessionPath & "/diff/src/relay/queue.py"
    check ruleOf(crFileDiff, fileReq, answer(404, routeNotFound(filePath))) == rrPerhapsAbsent
    let fake = newFakeIo()
    fake.queue(fileReq.url, answer(404, routeNotFound(filePath)))
    fake.queue(check.url, answer(200, "{}"))
    check fake.read(crFileDiff, fileReq).outcome == poNotProvided

suite "the session check decides what a 404 means":
  test "the route perhaps absent: 200 is not provided, anything else a failed read":
    for body in ["", routeNotFound(SessionPath & "/diff")]:
      let provided = newFakeIo()
      provided.queue(diffReq.url, answer(404, body))
      provided.queue(check.url, answer(200, "{}"))
      check provided.read(crDiff, diffReq).outcome == poNotProvided
      check provided.sent == @[diffReq.url, check.url]
      let checkFails = newFakeIo()
      checkFails.queue(diffReq.url, answer(404, body))
      checkFails.queue(check.url, answer(404))
      check checkFails.read(crDiff, diffReq).outcome == poFailed
    let checkUnknown = newFakeIo()
    checkUnknown.queue(diffReq.url, answer(404))
    checkUnknown.queue(check.url, answer(404, sessionNotFound))
    check checkUnknown.read(crDiff, diffReq).outcome == poSessionUnknown

  test "Session Not Found on the diff is unknown only when the check says so too":
    let unknown = newFakeIo()
    unknown.queue(diffReq.url, answer(404, sessionNotFound))
    unknown.queue(check.url, answer(404, sessionNotFound))
    check unknown.read(crDiff, diffReq).outcome == poSessionUnknown
    let known = newFakeIo()
    known.queue(diffReq.url, answer(404, sessionNotFound))
    known.queue(check.url, answer(200, "{}"))
    let read = known.read(crDiff, diffReq)
    check read.outcome == poFailed
    check sessionDiffOf(read).ok == false
    check not sessionDiffOf(read).sessionUnknown

  test "Session Not Found on the branch record and on a file: no check":
    let changes = newFakeIo()
    changes.queue(changesReq.url, answer(404, sessionNotFound))
    check changes.read(crChanges, changesReq).outcome == poSessionNotFound
    check changes.sent == @[changesReq.url]
    let file = newFakeIo()
    file.queue(fileReq.url, answer(404, sessionNotFound))
    check file.read(crFileDiff, fileReq).outcome == poFailed
    check file.sent == @[fileReq.url]

  test "no answer and anything else are failed reads, each logged":
    let fake = newFakeIo()
    fake.queue(diffReq.url, noAnswer("timed out after 5000 ms"))
    let none = fake.read(crDiff, diffReq)
    check none.outcome == poFailed
    check fake.logged == @["diff: no answer: timed out after 5000 ms"]
    fake.queue(fileReq.url, answer(500, problem("Internal Server Error", "boom", 500)))
    check fake.read(crFileDiff, fileReq).outcome == poFailed
    check fake.logged[1] == "file diff: HTTP 500: Internal Server Error: boom"

suite "reading a part again while the server captures it":
  test "four 503s: three re-reads, then the capture did not finish":
    let fake = newFakeIo()
    fake.queue(diffReq.url, answer(503, capturing(30)), answer(503, capturing(2)),
               answer(503, capturing(2)), answer(503, capturing(2)))
    let read = fake.read(crDiff, diffReq)
    check read.outcome == poStillCapturing
    check read.reads == 4
    check fake.waits == @[10_000, 2_000, 2_000]
    let result = sessionDiffOf(read)
    check not result.ok
    check result.stillCapturing

  test "a 503 then the answer":
    let fake = newFakeIo()
    fake.queue(diffReq.url, answer(503, capturing(1)),
               answer(200, $(%*{"diff": "", "to": {"kind": "git", "id": "x:worktree"}})))
    let read = fake.read(crDiff, diffReq)
    check read.outcome == poServed
    check read.reads == 2
    check fake.waits == @[1_000]

  test "nothing is read again once the reader stops waiting":
    let fake = newFakeIo()
    fake.stopAfter = 0
    fake.queue(diffReq.url, answer(503, capturing(1)), answer(200, "{}"))
    let read = fake.read(crDiff, diffReq)
    check read.outcome == poFailed
    check fake.sent == @[diffReq.url]

  test "the wait: the body's seconds, the header's, one second, at most ten":
    check retryWaitMs(answer(503, capturing(5))) == 5_000
    check retryWaitMs(answer(503, capturing(60))) == 10_000
    check retryWaitMs(answer(503, "{}", @[header("Retry-After", "3")])) == 3_000
    check retryWaitMs(answer(503, "{}")) == 1_000
    check retryWaitMs(answer(503, """{"retryAfterSeconds": "soon"}""",
                             @[header("Retry-After", "4")])) == 4_000
    check retryWaitMs(answer(503, capturing(1_000_000_000_000_000))) == 10_000

suite "what the panel gets":
  test "the diff: its files without hunks, against the session's start":
    let body = $(%*{"diff": RelayDiff, "files": [],
                    "to": {"kind": "snapshot", "id": "s-head", "contentId": "ah1s:abc"}})
    let served = sessionDiffOf(PartRead(outcome: poServed, body: body))
    check served.ok
    check served.value.base == DiffBase(id: "", label: "Session changes")
    check served.value.bases == @[served.value.base]
    check served.value.snapshot == SnapshotRef(id: "s-head", contentId: "ah1s:abc")
    check served.value.diff.files.len == 2
    check served.value.diff.files[0].path == "src/relay/backlog.py"
    check served.value.diff.files[0].oldPath == "src/relay/buffer.py"
    check served.value.diff.files[0].status == csRenamed
    check served.value.diff.files[1].path == "src/relay/queue.py"
    for f in served.value.diff.files:
      check not f.hasHunks
      check f.hunks.len == 0
    let inPlace = sessionDiffOf(PartRead(outcome: poServed,
      body: $(%*{"diff": RelayDiff, "to": {"kind": "git", "id": "s:worktree"}})))
    check inPlace.value.snapshot == SnapshotRef()

  test "a served answer that leaves its fields out is read with what it has":
    let bare = sessionDiffOf(PartRead(outcome: poServed, body: "{}"))
    check bare.ok
    check bare.value.diff.files.len == 0
    check bare.value.snapshot == SnapshotRef()
    let textOnly = sessionDiffOf(PartRead(outcome: poServed, body: $(%*{"diff": RelayDiff})))
    check textOnly.value.diff.files.len == 2
    check textOnly.value.snapshot == SnapshotRef()
    # A file's counts are the diff text's when the server names none.
    let backlogDiff = "diff --git" & RelayDiff.split("diff --git")[1]
    let file = fileDiffOf(PartRead(outcome: poServed, body: $(%*{"diff": backlogDiff})),
                          "src/relay/backlog.py")
    check file.ok
    check file.value.path == "src/relay/backlog.py"
    check file.value.oldPath == "src/relay/buffer.py"
    check file.value.added == 1
    check file.value.removed == 1
    # So is its status; a deletion and an addition of one path are a
    # modification.
    check file.value.status == csRenamed
    const added = "diff --git a/n b/n\nnew file mode 100644\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+x\n"
    const deleted = "diff --git a/n b/n\ndeleted file mode 100644\n--- a/n\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n"
    for (text, status) in [(added, csAdded), (deleted, csDeleted), (deleted & added, csModified)]:
      check fileDiffOf(PartRead(outcome: poServed, body: $(%*{"path": "n", "diff": text})),
                       "n").value.status == status
    # A file list that names no file leaves the diff text's files.
    let unnamed = sessionDiffOf(PartRead(outcome: poServed,
      body: $(%*{"diff": RelayDiff, "files": [{"status": "added"}, 3]})))
    check unnamed.value.diff.files.len == 2
    # And a listed file with no status has the diff text's.
    let listed = sessionDiffOf(PartRead(outcome: poServed,
      body: $(%*{"diff": added & RelayDiff, "files": [{"path": "n"},
                 {"path": "src/relay/backlog.py"}, {"path": "src/relay/queue.py"}]})))
    check listed.value.diff.files.mapIt(it.status) == @[csAdded, csRenamed, csModified]

  test "the server's file list names each file once, a type change as modified":
    const typeChange = """diff --git a/bin/run b/bin/run
deleted file mode 100755
--- a/bin/run
+++ /dev/null
@@ -1 +0,0 @@
-echo run
diff --git a/bin/run b/bin/run
new file mode 120000
--- /dev/null
+++ b/bin/run
@@ -0,0 +1 @@
+../tools/run
"""
    let served = sessionDiffOf(PartRead(outcome: poServed, body: $(%*{
      "diff": typeChange & RelayDiff,
      "files": [
        {"path": "bin/run", "status": "typeChanged", "linesAdded": 1, "linesRemoved": 1,
         "binary": false},
        {"path": "src/relay/backlog.py", "oldPath": "src/relay/buffer.py",
         "status": "renamed", "linesAdded": 1, "linesRemoved": 1, "binary": false},
        {"path": "src/relay/queue.py", "status": "modified", "linesAdded": 1,
         "linesRemoved": 0, "binary": false}],
      "to": {"kind": "git", "id": "s:worktree"}})))
    check served.ok
    var rows: seq[string]
    for f in served.value.diff.files:
      rows.add $f.status & " " & f.path & " " & f.oldPath & " +" & $f.added & " -" & $f.removed
      check not f.hasHunks
    check rows == @["M bin/run  +1 -1", "R src/relay/backlog.py src/relay/buffer.py +1 -1",
                    "M src/relay/queue.py  +1 -0"]
    let file = fileDiffOf(PartRead(outcome: poServed, body: $(%*{
      "path": "bin/run", "status": "typeChanged", "diff": typeChange,
      "linesAdded": 1, "linesRemoved": 1, "binary": false})), "bin/run")
    check file.value.status == csModified
    check file.value.hunks.len == 2
    check file.value.added == 1
    check file.value.removed == 1

  test "a file's hunks, its status as the server names it":
    let queueDiff = "diff --git" & RelayDiff.split("diff --git")[2]
    let f = fileDiffOf(PartRead(outcome: poServed, body: $(%*{
      "path": "src/relay/queue.py", "status": "typeChanged", "binary": false,
      "diff": queueDiff})), "src/relay/queue.py")
    check f.ok
    check f.value.path == "src/relay/queue.py"
    check f.value.status == csModified
    check f.value.hasHunks
    check f.value.hunks.len == 1
    check f.value.added == 1
    let deleted = fileDiffOf(PartRead(outcome: poServed,
      body: $(%*{"path": "src/old.py", "status": "deleted", "diff": "", "binary": true})),
      "src/old.py")
    check deleted.value.path == "src/old.py"
    check deleted.value.status == csDeleted
    check deleted.value.binary

  test "the branch record: always an answer, the plan not served":
    let served = reviewOf(PartRead(outcome: poServed, body: $(%*{
      "repo": "relay", "branch": "relay-backpressure", "stage": "landing",
      "record": {"implementation_files": [{"path": "src/relay/queue.py",
        "status": "modified", "category": "implementation"}]}})))
    check served.ok
    check not served.value.hasPlan
    check served.value.changes.isSome
    check served.value.changes.get.branch == "relay-backpressure"
    check served.value.changes.get.stage == bsLanding
    var names: seq[string]
    for part in served.value.unavailable:
      check part.reason == urNotServed
      names.add part.name
    check names == @["the plan", "milestone status", "the plan's spec changes",
      "spec approvals", "the plan's checks", "implementation details",
      "key source files", "deliverables", "staged cards",
      "where each requirement came from"]
    let cases = [(poSessionNotFound, "the changes record", urNotRecorded),
                 (poFailed, "the changes record", urCouldNotRead),
                 (poStillCapturing, "the changes record", urCouldNotRead),
                 (poNotProvided, "the branch's changes", urNotProvided)]
    for (outcome, name, reason) in cases:
      let r = reviewOf(PartRead(outcome: outcome, reason: "logged"))
      check r.ok
      check r.value.changes.isNone
      check r.value.unavailable.len == 11
      check r.value.unavailable[^1] == UnavailablePart(name: name, reason: reason)

  test "a read that did not serve, as the seam says it":
    check sessionDiffOf(PartRead(outcome: poNotProvided)).notProvided
    check sessionDiffOf(PartRead(outcome: poSessionUnknown)).sessionUnknown
    check fileDiffOf(PartRead(outcome: poFailed, reason: "x"), "a").error == "x"
    check fileContentOf(PartRead(outcome: poServed, body: "raw\x00bytes")).value == "raw\x00bytes"
    check fileContentOf(PartRead(outcome: poNotProvided)).notProvided

proc paths(vm: ChangesVM): seq[string] =
  for row in vm.files: result.add row.file.path

proc tabsShown(vm: ChangesVM): seq[ReviewTab] =
  for tab in vm.tabs: result.add tab.tab

proc pumpUntil(source: LiveDataSource; done: proc(): bool; timeoutMs = 10_000): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while getMonoTime() < deadline:
    discard source.pump()
    if done(): return true
    sleep(5)
  false

proc liveChanges(fake: FakeChanges; session: string;
                 logged: ref seq[string]): (LiveDataSource, ChangesVM) =
  let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
  source.logFailedReads(proc(line: string) = logged[].add line)
  let vm = newChangesVM(source, ReviewScope(taskId: "", sessionId: session))
  vm.load()
  (source, vm)

suite "LiveDataSource: a session's changes (fake server)":
  test "the branch, the diff after a capture, a file at the diff's head snapshot":
    let fake = startFakeChanges(capturingFirst = 2)
    let logged = new seq[string]
    let (source, vm) = liveChanges(fake, KnownSession, logged)
    check source.pumpUntil(proc(): bool = vm.state.val == asReady)
    check vm.branchHeader == "relay \xC2\xB7 relay-backpressure (relay-fix) \xC2\xB7 working"
    check vm.tabsShown == @[rtSpecChanges, rtTests, rtImplementation, rtCode]
    vm.selectTab(rtCode)
    check vm.rangeLabels == @["This session's changes", "Committed on relay-backpressure"]
    check vm.paths == @["src/relay/queue.py", "src/relay/limits.py"]
    check vm.files[1].mark == "Not in this session's changes"
    let diffPath = "/api/v1/sessions/" & KnownSession & "/diff"
    check requested().count(diffPath) == 3
    vm.selectFile("src/relay/queue.py")
    check source.pumpUntil(proc(): bool =
      vm.fileDiff("src/relay/queue.py").state == fdLoaded)
    check vm.fileDiff("src/relay/queue.py").file.hunks.len == 1
    check (diffPath & "/src/relay/queue.py?snapshotId=" & HeadSnapshot) in requested()
    check logged[].len == 0
    vm.dispose()
    source.close()
    fake.stop()

  test "a session the server does not know is the panel's error":
    let fake = startFakeChanges()
    let logged = new seq[string]
    let (source, vm) = liveChanges(fake, "no-such-session", logged)
    check source.pumpUntil(proc(): bool = vm.state.val == asError)
    check vm.error.val == "Session not found"
    check "/api/v1/sessions/no-such-session" in requested()
    check logged[].len == 2
    vm.dispose()
    source.close()
    fake.stop()

  test "a server without the branch route: the diff still shows, the branch not available":
    let fake = startFakeChanges()
    serveChanges.store(false)
    let logged = new seq[string]
    let (source, vm) = liveChanges(fake, KnownSession, logged)
    check source.pumpUntil(proc(): bool = vm.state.val == asReady)
    check vm.branchNotice ==
      "Not available: this Agent Harbor version does not provide the branch's changes"
    check vm.rangeLabels.len == 0
    vm.selectTab(rtCode)
    check vm.paths == @["src/relay/queue.py"]
    check logged[] == @["changes: HTTP 404: Not Found: API route not found"]
    vm.dispose()
    source.close()
    fake.stop()

  test "a file the server cannot read, and one whole":
    let fake = startFakeChanges()
    let logged = new seq[string]
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    source.logFailedReads(proc(line: string) = logged[].add line)
    var missingFile: DataResult[ChangedFile]
    var whole: DataResult[string]
    var answered = 0
    source.loadFileDiff(KnownSession, "", "src/none.py",
      proc(answer: DataResult[ChangedFile]) = missingFile = answer; inc answered)
    source.loadFileContent(KnownSession, "src/relay/queue.py", HeadSnapshot,
      proc(answer: DataResult[string]) = whole = answer; inc answered)
    check answered == 0
    check source.pumpUntil(proc(): bool = answered == 2)
    check not missingFile.ok
    check not missingFile.notProvided
    check whole.ok
    check whole.value == QueueText
    source.close()
    fake.stop()

  test "a path that names no file is refused on the next pump, never in the load":
    let fake = startFakeChanges()
    let logged = new seq[string]
    let source = newLiveDataSource(fake.baseUrl, readTimeoutMs = 2_000)
    source.logFailedReads(proc(line: string) = logged[].add line)
    var answer: DataResult[ChangedFile]
    var answered = false
    source.loadFileDiff(KnownSession, "", "src/../etc",
      proc(a: DataResult[ChangedFile]) = answer = a; answered = true)
    check not answered
    discard source.pump()
    check answered
    check not answer.ok
    check logged[].len == 1
    for r in requested(): check not r.contains("/diff/")
    source.close()
    fake.stop()

