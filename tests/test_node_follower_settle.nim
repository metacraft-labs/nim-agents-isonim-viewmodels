## `NodeHarborFollower` on Node: a final session's last events (CTF-M3). A
## real server writes a session's terminal status more than once, the last
## about 96 ms after the first (`ah` 0.6.17, measured 2026-11-29), so a read
## of the history between them misses the last one. The follower keeps the
## session's stream open until a short while after its newest event and then
## reads its count again, so what landed is posted before the session is
## said done (`hmSessionDone`); a session that ended earlier than that opens
## no stream.
##
## Test doubles, and why each is justified:
##
## - `support/fake_session_server` is a fake Agent Harbor server: it writes
##   an event right after the client's read of the session's history, every
##   time (`appendAfterHistoryRead`), which no real server does on demand.
##   The same case runs against a real server in `test_node_follower_sessions`
##   and in CodeTracer's window feed, where it fails only now and then.
##
## The follower runs as `tests/probes/node_follower_probe.nim` on Node
## (`support/node_probe`): a real `fetch` against the fake. Without `node`
## the cases fail: the follower runs only there.

import std/[json, sequtils, strutils, times, unittest]
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/[host_messages, session_events]
import ./support/[fake_session_server, node_probe]

probeJs = if nodeExe.len > 0: compileProbe() else: ""

proc stampedAt(at: int64; event: JsonNode): JsonNode =
  result = event.copy
  result["timestamp"] = %at

proc sessionFrames(messages: seq[HostMessage]): seq[string] =
  for m in messages:
    if m.stream == hsSession and m.kind == hmFrame: result.add m.data

proc doneAt(messages: seq[HostMessage]): int =
  ## Where the session was said done, -1 when it was not.
  for i, m in messages:
    if m.stream == hsSession and m.kind == hmSessionDone: return i
  -1

proc framesBefore(messages: seq[HostMessage]; at: int): seq[string] =
  for i, m in messages:
    if i >= at: break
    if m.stream == hsSession and m.kind == hmFrame: result.add m.data

suite "NodeHarborFollower: a final session's last events (fake server)":
  test "a terminal event written after the history was read is posted before done":
    doAssert nodeExe.len > 0, "no node on PATH: the follower runs only there"
    let now = int64(epochTime() * 1000)
    let fake = startFakeSession("failed", @[
      stampedAt(now - 300, statusEvent("running")),
      stampedAt(now - 200, userInput("Add jitter to the upload client.")),
      stampedAt(now - 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterHistoryRead(stampedAt(now, statusEvent("failed", "retried: still failing")))
    let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000,
                                finalSettleMs = 1_500)
    defer: probe.stop()
    probe.command("session-follow " & SessionId & " 1 0")
    let done = probe.waitFor(proc(m: seq[HostMessage]): bool = m.doneAt >= 0,
                             seconds = 20)
    let messages = probe.messages
    let before = messages.framesBefore(messages.doneAt)
    check done
    check before.len == 4
    check before.filterIt("still failing" in it).len == 1
    check messages.sessionFrames.len == 4

  test "an ended session past its settle window opens no stream; its count read again finds a late event":
    doAssert nodeExe.len > 0, "no node on PATH: the follower runs only there"
    let old = int64(epochTime() * 1000) - 60_000
    let fake = startFakeSession("failed", @[
      stampedAt(old, statusEvent("running")),
      stampedAt(old + 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterHistoryRead(stampedAt(old + 200, statusEvent("failed", "late: still failing")))
    let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000,
                                finalSettleMs = 1_500)
    defer: probe.stop()
    probe.command("session-follow " & SessionId & " 1 0")
    let done = probe.waitFor(proc(m: seq[HostMessage]): bool = m.doneAt >= 0,
                             seconds = 20)
    let messages = probe.messages
    let before = messages.framesBefore(messages.doneAt)
    check done
    check before.filterIt("late: still failing" in it).len == 1
    check streamsOpened() == 0

  test "an event written during the settle window is posted through the stream, before the window ends":
    doAssert nodeExe.len > 0, "no node on PATH: the follower runs only there"
    let now = int64(epochTime() * 1000)
    let fake = startFakeSession("failed", @[
      stampedAt(now - 200, statusEvent("running")),
      stampedAt(now - 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000,
                                finalSettleMs = 3_000)
    defer: probe.stop()
    probe.command("session-follow " & SessionId & " 1 0")
    let opened = probe.waitFor(proc(m: seq[HostMessage]): bool =
      m.sessionFrames.len >= 2 and streamsOpened() >= 1, seconds = 3)
    appendEvent(stampedAt(int64(epochTime() * 1000),
                          statusEvent("failed", "during the window")))
    # Well before the window ends (3 s after the newest event): only the
    # stream can have brought it.
    let live = probe.waitFor(proc(m: seq[HostMessage]): bool =
      m.sessionFrames.anyIt("during the window" in it), seconds = 1)
    let doneBefore = probe.messages.doneAt >= 0
    let done = probe.waitFor(proc(m: seq[HostMessage]): bool = m.doneAt >= 0,
                             seconds = 10)
    check opened
    check live
    check not doneBefore
    check done
    check probe.messages.sessionFrames.filterIt("during the window" in it).len == 1

  test "an event written between the count read and the history read is posted before done":
    # The history then holds more events than the count said: read again,
    # not replayed up to the stale count.
    doAssert nodeExe.len > 0, "no node on PATH: the follower runs only there"
    let old = int64(epochTime() * 1000) - 60_000
    let fake = startFakeSession("failed", @[
      stampedAt(old, statusEvent("running")),
      stampedAt(old + 100, statusEvent("failed", "the workspace could not be prepared"))])
    defer: fake.stop()
    appendAfterCountRead(stampedAt(old + 200, statusEvent("failed", "between: still failing")))
    let probe = startProbePiped(fake.baseUrl, "", readTimeoutMs = 2_000,
                                finalSettleMs = 1_500)
    defer: probe.stop()
    probe.command("session-follow " & SessionId & " 1 0")
    let done = probe.waitFor(proc(m: seq[HostMessage]): bool = m.doneAt >= 0,
                             seconds = 20)
    let messages = probe.messages
    let before = messages.framesBefore(messages.doneAt)
    check done
    check before.len == 3
    check before.filterIt("between: still failing" in it).len == 1
    check streamsOpened() == 0
