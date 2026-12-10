## A Node host for `test_node_follower.nim`: one `NodeHarborFollower` over
## the server the test started, standing in for a desktop app's main process.
##
## Arguments: `<baseUrl> <apiKey or -> <outFile> [after] [readTimeoutMs]
## [follow-ended] [finalSettleMs] [actionTimeoutMs]`.
## Every message the follower posts is appended to `outFile` as one line of
## the text IPC would carry (`encodeHostMessage`), so the test reads exactly
## what a window would receive. The probe's own lines are `{"probe": ...}`.
##
## Commands, one per line on stdin: `load <id> <pageSize>`, `close` (the
## follower stops; the probe writes `{"probe":"closed"}` once `close`
## returns) and `exit`. For the inbox (CTF-M7): `inbox-follow`,
## `inbox-read <id> <cursor>` and `inbox-post <id> <cursor> <next|prev>
## <expectedVersion> <landedOn, or ->`. For one session's activity
## (CTF-M3): `session-follow <id> <follow> <alreadyRead>` and
## `session-unfollow <id> <follow>`. For the operator's actions (CTF-M13):
## `action <request>`, the rest of the line a window's `HostActionRequest`
## as IPC carries it (`encodeActionRequest`).
##
## Compile: `nim js -d:nodejs`; run: `node <probe>.js ...`.

import std/[json, strutils]
import nim_agent_harbor
import nim_agents/agent_harbor/inbox_cursor
import nim_agents_isonim_viewmodels/agent_harbor/session_follows
import nim_agents_isonim_viewmodels/agent_harbor/node_follower

proc argv(i: int): cstring {.importjs: "(process.argv[# + 2] || '')".}
proc appendLine(path, line: cstring) {.importjs:
  "require('fs').appendFileSync(#, # + '\\n')".}
proc onStdinLine(callback: proc(line: cstring)) {.importjs: """
  ((cb) => {
    let buffered = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', (chunk) => {
      buffered += chunk;
      let at;
      while ((at = buffered.indexOf('\n')) >= 0) {
        cb(buffered.slice(0, at));
        buffered = buffered.slice(at + 1);
      }
    });
  })(#)""".}
proc exitNow() {.importjs: "process.exit(0)@".}

let
  baseUrl = $argv(0)
  key = $argv(1)
  outFile = argv(2)
  after = $argv(3)
  readTimeout = $argv(4)
  followEnded = $argv(5) == "follow-ended"
  settleText = $argv(6)
  actionTimeout = $argv(7)

let auth = if key.len == 0 or key == "-": HarborAuth(kind: akNone)
           else: apiKeyAuth(key)
let follower = newNodeHarborFollower(baseUrl,
  proc(message: HostMessage) = appendLine(outFile, cstring encodeHostMessage(message)),
  auth = auth, after = after,
  readTimeoutMs = (if readTimeout.len > 0: parseInt(readTimeout) else: 30_000),
  minBackoffMs = 100, maxBackoffMs = 1_000, followEnded = followEnded,
  finalSettleMs = (if settleText.len > 0 and settleText != "undefined" and settleText != "-":
                     parseInt(settleText) else: DefaultFinalSettleMs),
  actionTimeoutMs = (if actionTimeout.len > 0 and actionTimeout != "-":
                       parseInt(actionTimeout) else: 30_000))
appendLine(outFile, """{"probe":"started"}""")

onStdinLine(proc(line: cstring) =
  let text = ($line).strip
  if text.startsWith("action "):
    # The rest of the line is the window's request, as IPC carries it.
    try:
      follower.sendAction(decodeActionRequest(text["action ".len .. ^1]))
    except ValueError as refused:
      appendLine(outFile, cstring($(%*{"probe": "refused", "why": refused.msg})))
    return
  let words = text.splitWhitespace
  if words.len == 0: return
  case words[0]
  of "load":
    follower.load(parseInt(words[1]), parseInt(words[2]))
  of "inbox-follow":
    follower.followInbox()
  of "inbox-read":
    follower.readInbox(parseInt(words[1]), words[2])
  of "inbox-post":
    follower.postCursor(parseInt(words[1]), words[2], CursorPost(
      direction: (if words[3] == "next": pdNext else: pdPrev),
      expectedVersion: parseBiggestInt(words[4]),
      landedOn: (if words[5] == "-": "" else: words[5])))
  of "session-follow":
    follower.followSession(words[1], parseInt(words[2]), parseInt(words[3]))
  of "session-unfollow":
    follower.unfollowSession(words[1], parseInt(words[2]))
    appendLine(outFile, """{"probe":"unfollowed"}""")
  of "close":
    follower.close()
    appendLine(outFile, """{"probe":"closed"}""")
  of "exit":
    exitNow()
  else:
    appendLine(outFile, """{"probe":"unknown command"}"""))
