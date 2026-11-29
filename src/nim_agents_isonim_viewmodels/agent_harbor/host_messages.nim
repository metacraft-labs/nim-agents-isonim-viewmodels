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

  HostMessage* = object
    kind*: HostMessageKind
    stream*: HostStream     ## which stream (stream messages)
    event*, data*, id*: string
    ok*: bool
    text*: string
    loadId*: int            ## which load a listing (or read, or post) answers
    session*: string        ## the session of an `hsSession` message
    follow*: int            ## which of the window's follows of it
    missing*: bool          ## `hmSessionCount`: the server has no such session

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
  if result.kind in {hmFleet, hmInboxRead, hmCursorAnswer}:
    let loadId = node{"loadId"}
    if loadId.isNil or loadId.kind != JInt:
      raise newException(ValueError, "a listing's message names no load")
    result.loadId = int(loadId.getBiggestInt)
    let ok = node{"ok"}
    if ok.isNil or ok.kind != JBool:
      raise newException(ValueError, "a listing's message says no outcome")
    result.ok = ok.getBool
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
