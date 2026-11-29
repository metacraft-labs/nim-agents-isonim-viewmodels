## One session's activity in a desktop app (CTF-M3, the activity pane of an
## opened Agent Harbor tab): `NodeHarborFollower` follows the session on Node
## against a real, private Agent Harbor server, and a window's
## `HostFedDataSource` is fed what it posts (manager decision D92: the main
## process follows the server and forwards to each window over IPC).
##
## No mocks: each case starts `ah server start` through nim-agent-harbor's
## `testing/real_server` (fresh state, loopback, its own API key), creates
## probe sessions through the client a front-end uses, and runs
## `tests/probes/node_follower_probe.nim` on Node as the app's main process:
## a real `fetch` against the real server. The probe writes every message as
## the text IPC carries, and the fed cases decode them into a
## `HostFedDataSource`, as a window does.
##
## What the follower must give a window is what the native `LiveDataSource`
## gives its host (`test_live_session_activity.nim`): the count first, an
## ended session read once from its history and not followed live, a live
## session's replay and every later event once, a reconnect on an unchanged
## session that resets nothing and doubles nothing, and nothing more of a
## follow that was stopped. The check that no event is lost or doubled
## compares the events a window held while following the session live with
## the events of a follow made after it ended: the same events, as many
## times each (not in the same order: the server replays an ended session by
## timestamp).
##
## When no `ah` binary or no `node` is available every case fails with the
## reason printed: a skipped suite would read as a pass. Native (the test);
## the follower under test is JavaScript.

import std/[algorithm, json, monotimes, os, sequtils, strutils, times, unittest]
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/host_fed_source
import ./support/[node_probe, session_end]

const apiKey = "viewmodels-node-sessions-key"

let binary = serverBinary()
probeJs = if binary.len > 0 and nodeExe.len > 0: compileProbe() else: ""

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    fail()
  elif nodeExe.len == 0:
    echo "no `node` on PATH to run the follower"
    fail()
  elif probeJs.len == 0:
    echo "the Node probe did not compile"
    fail()
  else:
    body

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir)) == 0
  doAssert execShellCmd("git -C " & quoteShell(dir) &
    " -c user.name=node -c user.email=node@example.invalid" &
    " commit -q --allow-empty -m init") == 0

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc createSession(server: RealServer; prompt: string): string =
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let created = server.creator.createTask(probeTask(repoDir, prompt))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc historyCount(server: RealServer; id: string): int =
  server.creator.readEventHistoryJson(id, limit = 1)["total_count"].getInt()

proc waitForEnd(server: RealServer; id: string): bool =
  ## Until the server says the session ended (`support/session_end`): a
  ## probe session ends at its workspace or agent start, after seconds of
  ## quiet history on a loaded host.
  server.creator.waitForEnd(id)

proc waitForSettled(server: RealServer; id: string): bool =
  ## Until the session ended and its history stopped growing
  ## (`support/session_end`): the server still writes a failed session's
  ## terminal status after its first one, so a case that compares counts
  ## with the session's history, or follows it after its end, starts here.
  server.creator.waitForSettled(id)

proc settledCount(server: RealServer; id: string): int =
  ## The session's history count once it has not changed for two seconds:
  ## every event it writes, its last terminal ones included.
  var last = server.historyCount(id)
  var still = 0
  let deadline = getMonoTime() + initDuration(seconds = 20)
  while still < 4 and getMonoTime() < deadline:
    sleep(500)
    let now = server.historyCount(id)
    if now == last: inc still else: still = 0
    last = now
  last

proc ofFollow(messages: seq[HostMessage]; id: string; follow: int): seq[HostMessage] =
  messages.filterIt(it.stream == hsSession and it.session == id and
                    it.follow == follow)

proc kinds(messages: seq[HostMessage]; kind: HostMessageKind): seq[HostMessage] =
  messages.filterIt(it.kind == kind)

type Window = ref object
  ## A window's source, fed what the probe posted for one session.
  source: HostFedDataSource
  answers: seq[DataResult[SessionEventHistory]]
  live: seq[JsonNode]
  follows: seq[tuple[id: string, follow, alreadyRead: int]]

proc newWindow(): Window =
  let window = Window()
  proc follow(id: string; follow, alreadyRead: int) =
    window.follows.add (id, follow, alreadyRead)
  proc unfollow(id: string; follow: int) = discard
  window.source = newHostFedDataSource(proc(loadId, pageSize: int) = discard,
    sessions = SessionRequests(follow: follow, unfollow: unfollow))
  discard window.source.subscribeFleetFrames(proc(
      answer: DataResult[FleetFrame]): ProgressDelivery =
    if answer.ok and answer.value.kind == ffEvent:
      window.live.add answer.value.event
    pdUnchanged)
  window

proc load(window: Window; id: string) =
  window.source.loadSessionEvents(id, proc(answer: DataResult[SessionEventHistory]) =
    window.answers.add answer)

proc feed(window: Window; messages: seq[HostMessage]) =
  ## Every message as the window receives it: through the IPC text.
  for message in messages:
    discard window.source.deliver(decodeHostMessage(encodeHostMessage(message)))

proc held(window: Window): seq[string] =
  ## Every event the window holds, as sorted JSON text.
  if window.answers.len > 0 and window.answers[0].ok:
    for event in window.answers[0].value.rawEvents: result.add $event
  for event in window.live: result.add $event
  result.sort()

suite "NodeHarborFollower: one session's activity, for a window":
  test "a session followed the moment it ends gets every event it writes, once each, then done":
    # The server writes a session's terminal status more than once, the last
    # about 96 ms after the first (measured 2026-11-29): followed as the
    # first lands, the session's last events still reach the window before
    # it is said done (the follower's settle window).
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("ended node probe")
      require server.waitForEnd(id)
      let probe = startProbePiped(server.baseUrl, apiKey)
      defer: probe.stop()
      let window = newWindow()
      window.load(id)
      let follow = window.follows[0].follow
      probe.command("session-follow " & id & " " & $follow & " 0")
      let done = probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.ofFollow(id, follow).kinds(hmSessionDone).len > 0)
      let total = server.settledCount(id)
      sleep(500)
      let got = probe.messages.ofFollow(id, follow)
      window.feed(got)
      var framesBeforeDone = 0
      for m in got:
        if m.kind == hmSessionDone: break
        if m.kind == hmFrame: inc framesBeforeDone
      let counts = got.kinds(hmSessionCount)
      check total > 0
      check done
      check counts.len == 1
      check got[0].kind == hmSessionCount
      check got.kinds(hmFrame).len == total
      check framesBeforeDone == total
      check got.kinds(hmConnecting).len == 0
      check window.answers.len == 1
      check window.answers.len == 1 and window.answers[0].ok and
        window.answers[0].value.rawEvents.len + window.live.len == total
      check not window.source.followedLive(id)

  test "a session followed from its start holds what a follow after its end holds, once each":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let probe = startProbePiped(server.baseUrl, apiKey)
      defer: probe.stop()
      let id = server.createSession("live node probe")
      let window = newWindow()
      window.load(id)
      let follow = window.follows[0].follow
      probe.command("session-follow " & id & " " & $follow & " 0")
      require server.waitForSettled(id)
      sleep(1000)
      # The same session, followed again after it ended (read once).
      let after = newWindow()
      after.load(id)
      probe.command("session-follow " & id & " 99 0")
      let done = probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.ofFollow(id, 99).kinds(hmSessionDone).len > 0)
      let got = probe.messages
      window.feed(got.ofFollow(id, follow))
      # `after` asked for follow 1 of its own; the probe ran it as 99.
      after.feed(got.ofFollow(id, 99).mapIt(block:
        var message = it
        message.follow = after.follows[0].follow
        message))
      let followed = window.held
      let ended = after.held
      check done
      check got.ofFollow(id, follow).kinds(hmConnected).len >= 1
      check window.answers.len == 1
      check window.source.followedLive(id)
      check ended.len == server.historyCount(id)
      check followed.len == ended.len
      check followed == ended

  test "a reconnect on an unchanged session resets nothing and doubles nothing":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("reconnect node probe")
      require server.waitForSettled(id)
      let total = server.historyCount(id)
      # The ended session followed live, with a short silence allowed: its
      # stream stays open and quiet, so it reconnects every 1.5 s.
      let probe = startProbePiped(server.baseUrl, apiKey, readTimeoutMs = 1500,
                                  followEnded = true)
      defer: probe.stop()
      let window = newWindow()
      window.load(id)
      let follow = window.follows[0].follow
      probe.command("session-follow " & id & " " & $follow & " 0")
      let reconnected = probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.ofFollow(id, follow).kinds(hmConnecting).len >= 3, seconds = 30)
      let got = probe.messages.ofFollow(id, follow)
      window.feed(got)
      check total > 0
      check reconnected
      check got.kinds(hmSessionAgain).len == 0
      check got.kinds(hmFrame).len == total
      check window.answers.len == 1
      check window.answers.len == 1 and window.answers[0].ok and
        window.answers[0].value.rawEvents.len == total
      check window.live.len == 0

  test "a stopped follow posts nothing more":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let probe = startProbePiped(server.baseUrl, apiKey)
      defer: probe.stop()
      let id = server.createSession("unfollowed node probe")
      probe.command("session-follow " & id & " 1 0")
      let counted = probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.ofFollow(id, 1).kinds(hmSessionCount).len > 0)
      probe.command("session-unfollow " & id & " 1")
      discard probe.waitFor(proc(m: seq[HostMessage]): bool =
        probe.lines.anyIt(it{"probe"}.getStr == "unfollowed"))
      require server.waitForEnd(id)
      sleep(1000)
      var afterUnfollow = 0
      var unfollowed = false
      for line in probe.lines:
        if line{"probe"}.getStr == "unfollowed": unfollowed = true
        elif unfollowed and line{"stream"}.getStr == "session": inc afterUnfollow
      check counted
      check unfollowed
      check afterUnfollow == 0

  test "a session the server does not know is missing, and nothing more is posted":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let probe = startProbePiped(server.baseUrl, apiKey)
      defer: probe.stop()
      let window = newWindow()
      window.load("no-such-session")
      probe.command("session-follow no-such-session 1 0")
      let counted = probe.waitFor(proc(m: seq[HostMessage]): bool =
        m.ofFollow("no-such-session", 1).kinds(hmSessionCount).len > 0)
      sleep(1000)
      let got = probe.messages.ofFollow("no-such-session", 1)
      window.feed(got)
      check counted
      check got.len == 1
      check got.len == 1 and not got[0].ok and got[0].missing
      check window.answers.len == 1
      check window.answers.len == 1 and window.answers[0].missing
      check not window.source.following("no-such-session")
