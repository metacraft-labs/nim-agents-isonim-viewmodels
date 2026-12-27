## How the live source reads a session's changes from an Agent Harbor
## server, and what each answer means for the Changes panel.
##
## The four reads are agent-harbor's REST routes
## (https://github.com/agent-harbor/agent-harbor/blob/agents/specs/REST-Service/API.md):
##
## - `GET /api/v1/sessions/{id}/changes`: the session's branch and its net
##   committed change (`loadReviewRecord`);
## - `GET /api/v1/sessions/{id}/diff`: the session's changes, from its start
##   to its head, uncommitted work included (`loadChangeDiff`);
## - `GET /api/v1/sessions/{id}/diff/{path}`: one file's hunks
##   (`loadFileDiff`);
## - `GET /api/v1/sessions/{id}/files/content/{path}`: one file whole
##   (`loadFileContent`);
##
## and `GET /api/v1/sessions/{id}`, the session check, which decides what a
## 404 means. nim-agent-harbor's client builds every request.
##
## **The answers, in order.** Each answer takes the first rule that matches
## (`ruleOf`):
##
## 1. no answer (the transport failed or timed out): a failed read;
## 2. a `503` whose body's `code` is `inspection_in_progress`: the server is
##    still capturing the session's changes. The part is read again after the
##    body's `retryAfterSeconds` (else the `Retry-After` header, else one
##    second), at most `MaxRetryWaitMs`, and at most `MaxReReads` times; a
##    `503` after the last read is its own failed read
##    (`poStillCapturing`). Nothing is read again once the reader stops
##    waiting (`ChangesIo.wait` answers false: the source closed). A panel
##    restarted or disposed drops the answer when it comes;
## 3. perhaps the route is absent from this server: a `404` whose `detail`
##    is `API route not found` and whose `instance` is the request's path,
##    a `404` whose body is empty or not a JSON object, or a `2xx` that is
##    not a JSON object on a JSON route. The session check decides: `200`
##    is a route this server does not provide (`poNotProvided`); a `404`
##    titled `Session Not Found` goes on as rule 4; anything else is a
##    failed read;
## 4. a `404` titled `Session Not Found`. Every session route answers so
##    for a session the request's team cannot see, so it does not by itself
##    prove the session unknown: for `/changes` it is a session with no
##    branch record (`poSessionNotFound`); for `/diff` the session check
##    decides, and only a check that also answers `Session Not Found` makes
##    the session unknown (`poSessionUnknown`); for a file it is a failed
##    read of that file;
## 5. any other `404` on a file route: the file cannot be read;
## 6. anything else: a failed read.
##
## Rule 3 is checked before rules 4 and 5, so a server without the route is
## never read as a file that cannot be read. Every failed read logs its
## route, status, title and detail through `ChangesIo.log`; the panel shows
## only its own texts.
##
## The reads block: the live source runs them on a worker of their own, and
## the tests drive them with an `io` that answers as they say.

import std/[json, options, strutils]
import nim_everywhere
import nim_agents/agent_harbor/[change_diff, review_record]
import ./data_source

const
  MaxReReads* = 3
    ## How many times a part is read again while the server is still
    ## capturing the session's changes.
  MaxRetryWaitMs* = 10_000
    ## The longest wait before a part is read again.
  DefaultRetryWaitMs* = 1_000
    ## The wait when the server names none.
  ApiRouteNotFound* = "API route not found"
    ## The server's `detail` for a path under `/api` that no route serves.
  SessionNotFoundTitle* = "Session Not Found"
    ## The server's `title` for a session the request cannot see.
  InspectionInProgressCode* = "inspection_in_progress"
    ## The `code` of a `503` while the server captures a session's changes.

type
  ChangesRoute* = enum
    ## The route a read goes to.
    crChanges = "changes"
    crDiff = "diff"
    crFileDiff = "file diff"
    crFileContent = "file content"

  Reply* = object
    ## What one request got: the server's answer, or none (`answered`
    ## false), with what failed (`failure`).
    answered*: bool
    failure*: string
    response*: HttpResponse

  ReadRule* = enum
    ## The rule an answer takes (see the module's list).
    rrServed = "served"
    rrNoAnswer = "no answer"                 ## rule 1
    rrCapturing = "still capturing"          ## rule 2
    rrPerhapsAbsent = "perhaps absent"       ## rule 3
    rrSessionNotFound = "session not found"  ## rule 4
    rrFileUnreadable = "file unreadable"     ## rule 5
    rrOther = "other"                        ## rule 6

  PartOutcome* = enum
    ## What a read of a part comes to.
    poServed           ## `body` is the served answer
    poNotProvided      ## this server has no route for the part
    poSessionUnknown   ## the server does not know the session (`/diff`)
    poSessionNotFound  ## `/changes` answered `Session Not Found`
    poStillCapturing   ## the server was still capturing after the last read
    poFailed           ## the read failed

  PartRead* = object
    outcome*: PartOutcome
    body*: string
      ## The served body (`poServed`).
    reason*: string
      ## Why a read did not serve: the route, the status, the title and the
      ## detail, as logged.
    reads*: int
      ## How many requests went to the part's route, re-reads included.

  ChangesIo* = object
    ## What a read needs from the world: `send` carries one request (an
    ## answer, or none); `wait` waits before a re-read and answers false
    ## when the reader stopped waiting (the live source closed), so nothing
    ## is read again; `log` takes each failed read's line.
    send*: proc(request: HttpRequest): Reply {.closure.}
    wait*: proc(ms: int): bool {.closure.}
    log*: proc(line: string) {.closure.}

proc isFileRoute*(route: ChangesRoute): bool =
  route in {crFileDiff, crFileContent}

proc pathOf*(url: string): string =
  ## The path of an absolute URL: after its authority, before its query or
  ## fragment ("/" when it has none).
  var rest = url
  let scheme = rest.find("://")
  if scheme >= 0: rest = rest[scheme + 3 .. ^1]
  let slash = rest.find('/')
  if slash < 0: return "/"
  rest = rest[slash .. ^1]
  for stop in ['?', '#']:
    let at = rest.find(stop)
    if at >= 0: rest = rest[0 ..< at]
  rest

proc jsonObjectOf(body: string): Option[JsonNode] =
  ## The body as a JSON object; none when it is not one.
  if body.strip.len == 0: return none(JsonNode)
  try:
    let node = parseJson(body)
    if node.kind == JObject: some(node) else: none(JsonNode)
  except CatchableError:
    none(JsonNode)

proc headerOf(response: HttpResponse; name: string): string =
  for h in response.headers:
    if cmpIgnoreCase(h.name, name) == 0: return h.value
  ""

proc ruleOf*(route: ChangesRoute; request: HttpRequest; reply: Reply): ReadRule =
  ## The first rule the answer to `request` matches (the module's list).
  if not reply.answered: return rrNoAnswer
  let status = reply.response.status
  let body = jsonObjectOf(reply.response.body)
  if status == 503 and body.isSome and
      body.get{"code"}.getStr("") == InspectionInProgressCode:
    return rrCapturing
  if status == 404:
    if body.isNone: return rrPerhapsAbsent
    let problem = body.get
    if problem{"detail"}.getStr("") == ApiRouteNotFound and
        problem{"instance"}.getStr("") == pathOf(request.url):
      return rrPerhapsAbsent
    if problem{"title"}.getStr("") == SessionNotFoundTitle: return rrSessionNotFound
    if route.isFileRoute: return rrFileUnreadable
    return rrOther
  if status >= 200 and status < 300:
    if route != crFileContent and body.isNone: return rrPerhapsAbsent
    return rrServed
  rrOther

proc reasonOf(route: ChangesRoute; reply: Reply): string =
  ## A failed read's line for the log: the route, the status, the title
  ## and the detail.
  if not reply.answered: return $route & ": no answer: " & reply.failure
  result = $route & ": HTTP " & $reply.response.status
  let body = jsonObjectOf(reply.response.body)
  if body.isSome:
    let title = body.get{"title"}.getStr("")
    let detail = body.get{"detail"}.getStr("")
    if title.len > 0: result.add ": " & title
    if detail.len > 0: result.add ": " & detail

proc retryWaitMs*(reply: Reply): int =
  ## How long to wait before reading a capturing part again: the body's
  ## `retryAfterSeconds`, else the `Retry-After` header's seconds, else
  ## `DefaultRetryWaitMs`; never more than `MaxRetryWaitMs`.
  var seconds = -1
  let body = jsonObjectOf(reply.response.body)
  if body.isSome:
    # -1 when the body has no such field, or one that is not a whole number.
    seconds = body.get{"retryAfterSeconds"}.getInt(-1)
  if seconds < 0:
    try: seconds = parseInt(reply.response.headerOf("Retry-After").strip)
    except ValueError: seconds = -1
  if seconds < 0: DefaultRetryWaitMs
  elif seconds >= MaxRetryWaitMs div 1000: MaxRetryWaitMs
  else: seconds * 1000

proc isSessionNotFound(reply: Reply): bool =
  reply.answered and reply.response.status == 404 and
    jsonObjectOf(reply.response.body).map(proc(p: JsonNode): bool =
      p{"title"}.getStr("") == SessionNotFoundTitle).get(false)

proc failed(io: ChangesIo; route: ChangesRoute; reply: Reply; reads: int;
            outcome = poFailed): PartRead =
  result = PartRead(outcome: outcome, reason: reasonOf(route, reply), reads: reads)
  if not io.log.isNil: io.log(result.reason)

proc sessionNotFound(io: ChangesIo; route: ChangesRoute; reply: Reply; reads: int;
                     check: HttpRequest; checked: Option[Reply]): PartRead =
  ## Rule 4: what `Session Not Found` means on `route`. `checked` is the
  ## session check's answer when rule 3 already asked it.
  case route
  of crChanges:
    io.failed(route, reply, reads, poSessionNotFound)
  of crDiff:
    let answer = if checked.isSome: checked.get else: io.send(check)
    if answer.isSessionNotFound: io.failed(route, reply, reads, poSessionUnknown)
    else: io.failed(route, reply, reads)
  of crFileDiff, crFileContent:
    io.failed(route, reply, reads)

proc readPart*(io: ChangesIo; route: ChangesRoute; request, check: HttpRequest): PartRead =
  ## Reads one part through the answer rules: `request` to the part's
  ## route, `check` the session check. Blocks; run it on a worker.
  var reads = 0
  while true:
    let reply = io.send(request)
    inc reads
    case ruleOf(route, request, reply)
    of rrServed:
      return PartRead(outcome: poServed, body: reply.response.body, reads: reads)
    of rrCapturing:
      if reads > MaxReReads:
        return io.failed(route, reply, reads, poStillCapturing)
      if io.wait.isNil or not io.wait(retryWaitMs(reply)):
        return io.failed(route, reply, reads)
    of rrPerhapsAbsent:
      let checked = io.send(check)
      if checked.answered and checked.response.status == 200:
        return io.failed(route, reply, reads, poNotProvided)
      if checked.isSessionNotFound:
        return io.sessionNotFound(route, reply, reads, check, some(checked))
      return io.failed(route, reply, reads)
    of rrSessionNotFound:
      return io.sessionNotFound(route, reply, reads, check, none(Reply))
    of rrNoAnswer, rrFileUnreadable, rrOther:
      return io.failed(route, reply, reads)

# ---------------------------------------------------------------------------
# What the panel gets from each part
# ---------------------------------------------------------------------------

const
  LiveBase* = DiffBase(id: MergeBase, label: "Session changes")
    ## The one base the live source offers: `/diff` runs from the session's
    ## start to its head.
  PlanParts* = ["the plan", "milestone status", "the plan's spec changes",
                "spec approvals", "the plan's checks", "implementation details",
                "key source files", "deliverables", "staged cards",
                "where each requirement came from"]
    ## The parts of a plan no route serves, each shown where it would be as
    ## not available.

proc planNotServed(): seq[UnavailablePart] =
  for name in PlanParts:
    result.add UnavailablePart(name: name, reason: urNotServed)

proc statusOf(status: string): ChangeStatus =
  ## The server's file status as the VCS panel letters it; `typeChanged`
  ## reads as a modification.
  case status
  of "added": csAdded
  of "deleted": csDeleted
  of "renamed": csRenamed
  else: csModified

proc reviewOf*(read: PartRead): DataResult[TaskReview] =
  ## `/changes` read: always an answer, the plan not served. A served
  ## record is `changes`; otherwise the part that could not be shown says
  ## why, and the diff, files and cards still show.
  var review = TaskReview(hasPlan: false, unavailable: planNotServed())
  case read.outcome
  of poServed:
    review.changes = some(branchChangesFromJson(jsonObjectOf(read.body).get(newJObject())))
  of poSessionNotFound:
    review.unavailable.add UnavailablePart(name: "the changes record", reason: urNotRecorded)
  of poNotProvided:
    review.unavailable.add UnavailablePart(name: "the branch's changes", reason: urNotProvided)
  of poSessionUnknown, poStillCapturing, poFailed:
    review.unavailable.add UnavailablePart(name: "the changes record", reason: urCouldNotRead)
  success(review)

proc unserved[T](read: PartRead): DataResult[T] =
  ## A read that did not serve, as the seam says it.
  case read.outcome
  of poNotProvided: notProvidedResult[T](read.reason)
  of poSessionUnknown: sessionUnknownResult[T](read.reason)
  of poStillCapturing: DataResult[T](error: read.reason, stillCapturing: true)
  else: failure[T](read.reason)

proc statusInText(files: openArray[ChangedFile]; path: string): ChangeStatus =
  ## What a diff's text says became of `path`: its one entry's status, and a
  ## modification for none or for several (a type change's deletion and
  ## addition).
  var found: seq[ChangeStatus]
  for f in files:
    if f.path == path: found.add f.status
  if found.len == 1: found[0] else: csModified

proc filesOf(stats: openArray[JsonNode]; text: string): seq[ChangedFile] =
  ## The server's per-file list (`files[]`): each file once, its status as
  ## the server names it (a type change is one modified file, where the
  ## diff text holds a deletion and an addition) or, where it names none, as
  ## `text`, the answer's diff, has it, its previous path and its counts.
  var parsed: seq[ChangedFile]
  var isParsed = false
  for stat in stats:
    if stat.kind != JObject or stat{"path"}.getStr("").len == 0: continue
    let path = stat{"path"}.getStr("")
    var status = statusOf(stat{"status"}.getStr(""))
    if stat{"status"}.getStr("").len == 0:
      if not isParsed: parsed = parseUnifiedDiff(text).files
      isParsed = true
      status = parsed.statusInText(path)
    result.add ChangedFile(path: path,
      oldPath: stat{"oldPath"}.getStr(""), status: status,
      binary: stat{"binary"}.getBool(false), added: stat{"linesAdded"}.getInt(0),
      removed: stat{"linesRemoved"}.getInt(0))

proc sessionDiffOf*(read: PartRead): DataResult[SessionDiff] =
  ## `/diff` read: the changed files without their hunks (each file's are
  ## read when it is opened), against `LiveBase`. The files are the
  ## server's per-file list when it names any, else those of the diff text.
  ## A snapshot-backed diff names its head snapshot, so the file reads are
  ## pinned to it; an in-place session's (`kind` `git`) names none.
  if read.outcome != poServed: return unserved[SessionDiff](read)
  let body = jsonObjectOf(read.body).get(newJObject())
  var diff = ChangeDiff()
  diff.files = filesOf(body{"files"}.getElems(), body{"diff"}.getStr(""))
  if diff.files.len == 0:
    diff = parseUnifiedDiff(body{"diff"}.getStr(""))
  for f in diff.files.mitems:
    f.hasHunks = false
    f.hunks = @[]
  var snapshot = SnapshotRef()
  let to = body{"to"}
  if to{"kind"}.getStr("") == "snapshot":
    snapshot = SnapshotRef(id: to{"id"}.getStr(""), contentId: to{"contentId"}.getStr(""))
  success(SessionDiff(diff: diff, base: LiveBase, bases: @[LiveBase], snapshot: snapshot))

proc fileDiffOf*(read: PartRead; path: string): DataResult[ChangedFile] =
  ## `/diff/{path}` read: the file with its hunks, its status, previous
  ## path and counts as the server names them, each the diff text's where it
  ## names none. A type change's diff text holds a deletion and an addition
  ## of the path: its hunks are both's, its status a modification.
  if read.outcome != poServed: return unserved[ChangedFile](read)
  let body = jsonObjectOf(read.body).get(newJObject())
  let parsed = parseUnifiedDiff(body{"diff"}.getStr(""))
  let named = body{"path"}.getStr(path)
  var f = ChangedFile(path: named)
  var statuses: seq[ChangeStatus]
  for entry in parsed.files:
    if entry.path == named or parsed.files.len == 1:
      if f.hunks.len == 0 and f.oldPath.len == 0: f.oldPath = entry.oldPath
      f.hunks.add entry.hunks
      f.added += entry.added
      f.removed += entry.removed
      f.binary = f.binary or entry.binary
      statuses.add entry.status
  f.status = if body{"status"}.getStr("").len > 0: statusOf(body{"status"}.getStr(""))
             elif statuses.len == 1: statuses[0]
             else: csModified
  f.oldPath = body{"oldPath"}.getStr(f.oldPath)
  f.binary = body{"binary"}.getBool(f.binary)
  f.added = body{"linesAdded"}.getInt(f.added)
  f.removed = body{"linesRemoved"}.getInt(f.removed)
  f.hasHunks = true
  success(f)

proc fileContentOf*(read: PartRead): DataResult[string] =
  ## `/files/content/{path}` read: the file as served.
  if read.outcome != poServed: return unserved[string](read)
  success(read.body)
