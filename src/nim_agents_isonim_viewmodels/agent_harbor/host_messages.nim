## The messages a host that follows an Agent Harbor server posts to the
## windows it serves, and their text as IPC carries it.
##
## A desktop front-end's main process follows the server (manager decision
## D92) and forwards what it reads to each window, whose
## `HostFedDataSource` delivers it to the viewmodels. These are the same
## plain messages the native `LiveDataSource`'s workers post to its host
## thread: a stream's connection state, one feed frame as sent (`event`,
## `data`, `id`), and a listing's answer (`ok`, then the JSON body or the
## error). Frames and listings are decoded only where they are delivered, so
## both sides of the boundary agree on the wire by construction.
##
## The inbox (CTF-M7) travels the same way: the inbox stream's frames
## (`hsInbox`), a read's answer (`hmInboxRead`, by the window's load id), a
## cursor post's answer (`hmCursorAnswer`, by the window's post id), and
## `hmStreamGone` when the server does not serve the inbox stream.
##
## One session's activity (CTF-M3) travels the same way, on `hsSession`:
## every message names its `session` and the `follow` the window asked for
## (so what an earlier follow of the session sent is told apart), and says
## what the native source's session workers say: the history's count first
## (`hmSessionCount`: `ok` and the count, or the error, `missing` for a
## session the server does not know), then the connection state and each
## event as sent (`hmFrame`), `hmSessionAgain` with the new count when the
## session is read again from its start, and `hmSessionDone` with its status
## when a session in a final state was read once and is not followed live.
##
## The operator's actions (CTF-M13) go the other way first: the window
## builds an action's request with no key (`HostActionRequest`: the method,
## the path under `/api/v1/`, the body, an id, and the action's request id,
## which the host sends as the `Idempotency-Key` header) and asks the host
## to send it; the host adds the server and its credentials, sends it, and
## answers with `hmActionAnswer` by that id: `ok` and the receipt's words,
## or the refusal (a request that never left, its connection not made, is
## one too), `missing` for a 404, or `unconfirmed` when no answer came back
## after it was sent (the connection failed, or none came within the
## write's timeout) or the answer was a 5xx, which does not say whether the
## write was applied (`unconfirmedStatus`). A request whose path is not
## under `/api/v1/`, whose method is not `POST` or `PUT`, or whose request
## id is no header value, is refused when it is read, so a window cannot
## make the host send anything else with its key.
##
## The text is one JSON object per message. Pure: native and JavaScript.

import std/[json, strutils]

type
  HostStream* = enum
    ## A stream the host follows.
    hsLifecycle = "lifecycle"  ## `GET /api/v1/session-lifecycle/events`
    hsInbox = "inbox"          ## `GET /api/v1/inbox/events`
    hsSession = "session"      ## `GET /api/v1/sessions/{id}/events`, one per
                               ## followed session

  HostMessageKind* = enum
    hmConnecting = "connecting"     ## the host opens a connection
    hmConnected = "connected"       ## that connection delivered its first frame
    hmDisconnected = "disconnected" ## it ended or failed; `text` says why
    hmFrame = "frame"               ## one feed frame: `event`, `data`, `id`
    hmFleet = "fleet"               ## a listing answered: `ok`, then `text`
                                    ## is the JSON body or the error
    hmInboxRead = "inbox-read"      ## an inbox read answered (`loadId`), as
                                    ## `hmFleet`
    hmCursorAnswer = "cursor-answer"  ## a cursor post answered (`loadId` is
                                      ## the post's), as `hmFleet`
    hmStreamGone = "stream-gone"    ## the server does not serve the stream;
                                    ## `text` says why; it is not asked again
    hmSessionCount = "session-count"  ## a followed session's history count:
                                      ## `ok`, then `text` is the count or the
                                      ## error (`missing`: an unknown session)
    hmSessionAgain = "session-again"  ## the session is read again from its
                                      ## start: `text` is the new count
    hmSessionDone = "session-done"    ## a session in a final state was read
                                      ## once, not followed live: `text` is
                                      ## its status
    hmActionAnswer = "action-answer"  ## an action was answered (`loadId` is
                                      ## the window's request id): `ok`, then
                                      ## `text` is the receipt's words or the
                                      ## refusal; `missing` for a 404;
                                      ## `unconfirmed` when no answer came,
                                      ## or a 5xx

  HostMessage* = object
    kind*: HostMessageKind
    stream*: HostStream     ## which stream (stream messages)
    event*, data*, id*: string
    ok*: bool
    text*: string
    loadId*: int            ## which load a listing (or read, or post) answers
    session*: string        ## the session of an `hsSession` message
    follow*: int            ## which of the window's follows of it
    missing*: bool          ## `hmSessionCount`: the server has no such session;
                            ## `hmActionAnswer`: the refusal was a 404
    unconfirmed*: bool      ## `hmActionAnswer`: sent, and no answer came back,
                            ## or a 5xx (`text` says which): it may have been
                            ## applied

  HostActionRequest* = object
    ## An action's request as a window asks its host to send it: everything
    ## but the server and the credentials, which only the host holds.
    id*: int                ## the window's id for it, which the answer names
    httpMethod*: string     ## `POST` or `PUT`
    path*: string           ## under `/api/v1/`
    body*: string           ## JSON text, or "" for none
    what*: string           ## the action's kind, named in an error
    idempotencyKey*: string
      ## The action's request id, which the host sends as the request's
      ## `Idempotency-Key` header ("" for none): at most
      ## `MaxIdempotencyKeyLen` visible ASCII characters.

proc toJson*(message: HostMessage): JsonNode =
  result = %*{"kind": $message.kind, "stream": $message.stream}
  if message.stream == hsSession:
    result["session"] = %message.session
    result["follow"] = %message.follow
  case message.kind
  of hmConnecting, hmConnected: discard
  of hmDisconnected, hmStreamGone, hmSessionAgain, hmSessionDone:
    result["text"] = %message.text
  of hmSessionCount:
    result["ok"] = %message.ok
    result["missing"] = %message.missing
    result["text"] = %message.text
  of hmFrame:
    result["event"] = %message.event
    result["data"] = %message.data
    result["id"] = %message.id
  of hmFleet, hmInboxRead, hmCursorAnswer:
    result["loadId"] = %message.loadId
    result["ok"] = %message.ok
    result["text"] = %message.text
  of hmActionAnswer:
    result["loadId"] = %message.loadId
    result["ok"] = %message.ok
    result["missing"] = %message.missing
    if message.unconfirmed: result["unconfirmed"] = %true
    result["text"] = %message.text

proc encodeHostMessage*(message: HostMessage): string =
  ## The message's text, as IPC carries it.
  $message.toJson

proc stringField(node: JsonNode; name: string): string =
  let field = node{name}
  if field.isNil: return ""
  if field.kind != JString:
    raise newException(ValueError, "a host message's `" & name &
      "` is not a string")
  field.getStr

proc hostMessageFromJson*(node: JsonNode): HostMessage =
  ## The message `node` carries; raises `ValueError` naming what is wrong.
  if node.isNil or node.kind != JObject:
    raise newException(ValueError, "a host message is not a JSON object")
  try:
    result.kind = parseEnum[HostMessageKind](node.stringField("kind"))
  except ValueError:
    raise newException(ValueError, "a host message names no known kind")
  let stream = node.stringField("stream")
  if stream.len > 0:
    try:
      result.stream = parseEnum[HostStream](stream)
    except ValueError:
      raise newException(ValueError, "a host message names no known stream")
  result.event = node.stringField("event")
  result.data = node.stringField("data")
  result.id = node.stringField("id")
  result.text = node.stringField("text")
  if result.kind in {hmFleet, hmInboxRead, hmCursorAnswer, hmActionAnswer}:
    let loadId = node{"loadId"}
    if loadId.isNil or loadId.kind != JInt:
      raise newException(ValueError, "a listing's message names no load")
    result.loadId = int(loadId.getBiggestInt)
    let ok = node{"ok"}
    if ok.isNil or ok.kind != JBool:
      raise newException(ValueError, "a listing's message says no outcome")
    result.ok = ok.getBool
  if result.kind == hmActionAnswer:
    let missing = node{"missing"}
    result.missing = not missing.isNil and missing.kind == JBool and missing.getBool
    let unconfirmed = node{"unconfirmed"}
    result.unconfirmed = not result.ok and not unconfirmed.isNil and
      unconfirmed.kind == JBool and unconfirmed.getBool
  if result.kind in {hmSessionCount, hmSessionAgain, hmSessionDone} and
      result.stream != hsSession:
    raise newException(ValueError, "a session's message names no session stream")
  if result.stream == hsSession:
    result.session = node.stringField("session")
    if result.session.len == 0:
      raise newException(ValueError, "a session's message names no session")
    let follow = node{"follow"}
    if follow.isNil or follow.kind != JInt:
      raise newException(ValueError, "a session's message names no follow")
    result.follow = int(follow.getBiggestInt)
  if result.kind == hmSessionCount:
    let ok = node{"ok"}
    if ok.isNil or ok.kind != JBool:
      raise newException(ValueError, "a session's count says no outcome")
    result.ok = ok.getBool
    let missing = node{"missing"}
    result.missing = not missing.isNil and missing.kind == JBool and missing.getBool

proc decodeHostMessage*(text: string): HostMessage =
  ## The message a text carries; raises `ValueError` naming what is wrong.
  var node: JsonNode
  try:
    node = parseJson(text)
  except:
    # A bare `except`: on the JavaScript backend `parseJson` throws the
    # engine's own `SyntaxError`, which no Nim exception type catches.
    raise newException(ValueError, "a host message is not JSON")
  hostMessageFromJson(node)

# ---------------------------------------------------------------------------
# An action's request, from a window to its host
# ---------------------------------------------------------------------------

const
  ActionPathPrefix* = "/api/v1/"
    ## Every action's path is under it; the host sends nothing else.
  MaxIdempotencyKeyLen* = 255
    ## The longest request id a host sends as an `Idempotency-Key`.

proc encodeActionRequest*(request: HostActionRequest): string =
  ## The request's text, as IPC carries it.
  var node = %*{"id": request.id, "method": request.httpMethod, "path": request.path,
                "body": request.body, "what": request.what}
  if request.idempotencyKey.len > 0:
    node["idempotencyKey"] = %request.idempotencyKey
  $node

proc checkActionRequest*(request: HostActionRequest) =
  ## Raises `ValueError` for a request the host must not send: a method
  ## other than `POST` or `PUT`, a path outside `ActionPathPrefix`, or a
  ## request id that is no header value (longer than `MaxIdempotencyKeyLen`,
  ## or holding anything but visible ASCII).
  if request.httpMethod notin ["POST", "PUT"]:
    raise newException(ValueError, "an action request's method is not POST or PUT")
  if not request.path.startsWith(ActionPathPrefix) or ".." in request.path:
    raise newException(ValueError, "an action request's path is not under " &
      ActionPathPrefix)
  if request.idempotencyKey.len > MaxIdempotencyKeyLen:
    raise newException(ValueError, "an action request's request id is too long")
  for c in request.idempotencyKey:
    if c notin {'!' .. '~'}:
      raise newException(ValueError,
        "an action request's request id is not a header value")

proc actionReceiptWords*(answer: JsonNode): string =
  ## What the server said about an accepted action, in a few words, the same
  ## from every host: a prompt's delivery state when it gives one.
  let state = if answer.isNil: nil else: answer{"deliveryState"}
  if state != nil and state.kind == JString and state.getStr().len > 0:
    "accepted by Agent Harbor (delivery " & state.getStr() & ")"
  else:
    "accepted by Agent Harbor"

proc unconfirmedStatus*(status: int): bool =
  ## Whether an error status leaves a write not confirmed rather than
  ## refused: a 5xx -- the server's own failure, or a gateway's 502, 503 or
  ## 504 in front of it -- does not say whether the write was applied before
  ## it failed. It is answered `unconfirmed`, so its Retry sends the write
  ## again under the same request id and a second press does not send it
  ## under a new one. A 4xx is a refusal. The same on every host.
  status >= 500

proc unconfirmedWords*(what: string; status: int;
                       reason, detail: string): string =
  ## A 5xx answer to a write, in a few words, the same from every host: the
  ## status, then the reason and the message the server gave, if any.
  result = "Agent Harbor answered the " & what & " with HTTP " & $status
  if reason.len > 0: result.add " (" & reason & ")"
  if detail.len > 0: result.add ": " & detail

proc decodeActionRequest*(text: string): HostActionRequest =
  ## The request a text carries; raises `ValueError` naming what is wrong,
  ## including a method or a path the host must not send.
  var node: JsonNode
  try:
    node = parseJson(text)
  except:
    # A bare `except`: on JavaScript `parseJson` throws a `SyntaxError`.
    raise newException(ValueError, "an action request is not JSON")
  if node.kind != JObject:
    raise newException(ValueError, "an action request is not a JSON object")
  let id = node{"id"}
  if id.isNil or id.kind != JInt:
    raise newException(ValueError, "an action request names no id")
  result.id = int(id.getBiggestInt)
  result.httpMethod = node.stringField("method")
  result.path = node.stringField("path")
  result.body = node.stringField("body")
  result.what = node.stringField("what")
  result.idempotencyKey = node.stringField("idempotencyKey")
  checkActionRequest(result)
