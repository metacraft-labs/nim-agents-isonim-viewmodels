## One session's activity, live: `SessionTimelineVM` over `LiveDataSource`
## against a real, private Agent Harbor server (CTF-M3, the activity pane of
## an opened Agent Harbor tab).
##
## No mocks: each case starts `ah server start` through nim-agent-harbor's
## `testing/real_server` (fresh state, loopback, its own API key), creates
## probe sessions through the client a front-end uses, and reads them through
## the source. The source's streams run on its worker threads; the test is
## the host and calls `pump()`, as a UI loop does.
##
## What the source must give the timeline: the session's events as the
## server sends them (`loadSessionEvents`, the stream's replay of the
## session, counted against the history's `total_count`), then each later
## event once (`ffEvent` frames, numbered by their place in the session), and
## nothing more for a session it was told to stop following
## (`unfollowSession`). The check that no event is lost or doubled compares
## the timeline followed live with one loaded after the session ended: the
## two must draw the same lines, as many times each. Not in the same order:
## the server sends a running session's events in the order they happen and
## replays an ended one's by timestamp, and a probe session has an event
## stamped in whole seconds that the replay puts first (measured against
## `ah` 0.6.17, 2026-11-28).
##
## Checks sit outside the reactive roots on purpose: a `check` inside a
## closure records its failure in a global and the case still reports OK, so
## each case collects what it saw and asserts afterwards.
##
## When no `ah` binary is available every case fails with the reason printed:
## a skipped suite would read as a pass. Native only.

import std/[algorithm, monotimes, os, strutils, times, unittest]
import isonim/core/[owner, signals]
import nim_everywhere
import nim_agent_harbor
import nim_agent_harbor/testing/real_server
import nim_agents_isonim_viewmodels
import nim_agents_isonim_viewmodels/agent_harbor/live_source
import nim_agents_isonim_viewmodels/agent_harbor/session_timeline_vm

const apiKey = "viewmodels-live-activity-key"

proc pumpUntil(source: LiveDataSource; done: proc(): bool;
               seconds = 30): bool =
  ## Pumps as a UI loop would until `done` holds or the deadline passes.
  let deadline = getMonoTime() + initDuration(seconds = seconds)
  while getMonoTime() < deadline:
    discard source.pump()
    if done(): return true
    sleep(20)
  false

proc settle(source: LiveDataSource; ms: int) =
  ## Keeps pumping for `ms`, so late deliveries would show.
  let deadline = getMonoTime() + initDuration(milliseconds = ms)
  while getMonoTime() < deadline:
    discard source.pump()
    sleep(20)

proc gitRepo(dir: string) =
  createDir(dir)
  doAssert execShellCmd("git init -q -b main " & quoteShell(dir)) == 0
  doAssert execShellCmd("git -C " & quoteShell(dir) &
    " -c user.name=live -c user.email=live@example.invalid" &
    " commit -q --allow-empty -m init") == 0

proc creator(server: RealServer): HarborClient =
  newHarborClient(server.baseUrl, nativeTransport(), apiKeyAuth(apiKey))

proc createSession(server: RealServer; prompt: string): string =
  ## Creates a probe session through an independent blocking client and
  ## returns its id.
  let repoDir = server.root / "repo"
  if not dirExists(repoDir): gitRepo(repoDir)
  let created = server.creator.createTask(probeTask(repoDir, prompt))
  doAssert created.sessionIds.len == 1
  created.sessionIds[0]

proc historyCount(server: RealServer; id: string): int =
  server.creator.readEventHistoryJson(id, limit = 1)["total_count"].getInt()

proc waitForEnd(server: RealServer; id: string) =
  ## Until the session's history stops growing: a probe session ends at its
  ## workspace or agent start within seconds, and may add a last `status`
  ## after its lifecycle says it completed.
  var last = -1
  var still = 0
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while getMonoTime() < deadline and still < 4:
    sleep(500)
    let now = server.historyCount(id)
    if now == last and now > 0: inc still else: still = 0
    last = now

proc texts(vm: SessionTimelineVM): seq[string] =
  ## Every line the timeline draws with every group and item open.
  vm.expandAll()
  for line in vm.lines: result.add line.text

let binary = serverBinary()

template needsServer(body: untyped) =
  if binary.len == 0:
    echo "no Agent Harbor server binary: `ah` is not on PATH and " &
      "AH_SERVER_BIN is unset"
    fail()
  else:
    body

suite "SessionTimelineVM over LiveDataSource":
  test "a session loaded after its end shows its events":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("ended probe")
      server.waitForEnd(id)
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var state = asIdle
      var empty = true
      var lines: seq[string]
      var following = false
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        source.settle(500)
        state = vm.state.val
        empty = vm.isEmpty
        lines = vm.texts
        following = source.following(id)
        vm.dispose()
        disposeRoot()
      check state == asReady
      check not empty
      check lines.len > 0
      check following

  test "a session followed from its start draws what a load after its end draws":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      # A session created and opened at once: most of its events arrive
      # after the load, through the stream.
      let id = server.createSession("live probe")
      var liveLines, laterLines: seq[string]
      var liveState, laterState = asIdle
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        server.waitForEnd(id)
        source.settle(1000)
        liveState = vm.state.val
        liveLines = vm.texts
        vm.dispose()
        disposeRoot()
      source.unfollowSession(id)
      let fresh = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: fresh.close()
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(fresh, id)
        vm.load()
        discard fresh.pumpUntil(proc(): bool = vm.state.val != asLoading)
        fresh.settle(500)
        laterState = vm.state.val
        laterLines = vm.texts
        vm.dispose()
        disposeRoot()
      check liveState == asReady
      check laterState == asReady
      check liveLines.len > 0
      check liveLines.len == laterLines.len
      check liveLines.sorted == laterLines.sorted

  test "a session no longer followed gets nothing more":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      let id = server.createSession("unfollowed probe")
      # The session's own events, counted as the source delivers them; its
      # lifecycle frames come from the fleet's feed, which the source keeps
      # following, so they are not counted.
      var eventsAfterUnfollow = 0
      var unfollowed = false
      var followingBefore, followingAfter: bool
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        let counting = source.subscribeFleetFrames(proc(
            answer: DataResult[FleetFrame]): ProgressDelivery =
          if unfollowed and answer.ok and answer.value.kind == ffEvent and
              answer.value.sessionId == id:
            inc eventsAfterUnfollow
          pdUnchanged)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        followingBefore = source.following(id)
        source.unfollowSession(id)
        unfollowed = true
        followingAfter = source.following(id)
        server.waitForEnd(id)
        source.settle(1000)
        counting.cancel()
        vm.dispose()
        disposeRoot()
      check followingBefore
      check not followingAfter
      check eventsAfterUnfollow == 0

  test "a session the server does not know cannot be loaded, never empty":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey))
      defer: source.close()
      var state = asIdle
      var unresolvable = ""
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, "no-such-session")
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        state = vm.state.val
        unresolvable = vm.unresolvable.val
        vm.dispose()
        disposeRoot()
      check state == asError
      check unresolvable.len > 0
      check not source.following("no-such-session")

  test "a refused history is an error that names the refusal":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("refused probe")
      let source = newLiveDataSource(server.baseUrl)   # no credentials
      defer: source.close()
      var state = asIdle
      var error = ""
      createRoot proc(disposeRoot: proc()) =
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val != asLoading)
        state = vm.state.val
        error = vm.error.val
        vm.dispose()
        disposeRoot()
      check state == asError
      check "401" in error

suite "SessionTimelineVM over LiveDataSource: a dropped session stream":
  # Interim, until Agent Harbor's session stream can be resumed: its live
  # frames carry no id after the first, and its replay is ordered unlike the
  # live stream, so a reconnect cannot pick up where the last connection
  # stopped. The source reads the session again from its start and says so
  # with a reset, and the timeline loads again.
  test "a dropped connection causes exactly one reset and no doubled lines":
    needsServer:
      let server = startServer(binary, apiKey)
      defer: server.stop()
      let id = server.createSession("dropped probe")
      server.waitForEnd(id)
      # An ended session's stream stays open and silent, so a short read
      # deadline drops it; the long wait before reconnecting leaves one
      # reconnect in the window below.
      let source = newLiveDataSource(server.baseUrl, apiKeyAuth(apiKey),
        readTimeoutMs = 1500, minBackoffMs = 4000, maxBackoffMs = 4000)
      defer: source.close()
      var sessionResets = 0
      var before, after: seq[string]
      var readyAgain = false
      createRoot proc(disposeRoot: proc()) =
        let resets = source.subscribeResets(proc(
            answer: DataResult[StreamReset]): ProgressDelivery =
          if answer.ok and SessionStreamResetReason in answer.value.reason:
            inc sessionResets
          pdUnchanged)
        let vm = newSessionTimelineVM(source, id)
        vm.load()
        discard source.pumpUntil(proc(): bool = vm.state.val == asReady)
        before = vm.texts
        discard source.pumpUntil(proc(): bool = sessionResets > 0, seconds = 20)
        readyAgain = source.pumpUntil(proc(): bool = vm.state.val == asReady)
        source.settle(2000)
        after = vm.texts
        resets.cancel()
        vm.dispose()
        disposeRoot()
      check before.len > 0
      check sessionResets == 1
      check readyAgain
      check after == before
